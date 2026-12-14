#!/usr/bin/env python3
"""Validate the immutable, reconciliation-aware Indusfood deployment evidence."""
import hashlib
import json
import re
import sys
from datetime import datetime, timezone
from pathlib import Path
from zipfile import ZipFile

ORIGINAL_SHA = "012e708d92a37bf037b623cbff2b83f5765df369"
ORIGINAL_RUN = "49304519015"
ORIGINAL_ARTIFACT = 16762981286
ORIGINAL_DIGEST = "a13a594db470e199119a63266572a76ee79efdbb2495a1eb1884349b1039ceb5"
VERSIONS = frozenset("20261208100000 20261209110000 20261209120000 20261209130000 20261209140000 20261209150000 20261209160000 20261209170000 20261210183729 20261211090000 20261211110000 20261211130000 20261211150000 20261211220000 20261212033000 20261212050000 20261212050100 20261212090108 20261214074500".split())
EXPECTED_COUNTS = {"canonical": 558, "beforeRemote": 525, "afterRemote": 544, "applied": 19}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def load(path):
    return json.loads(Path(path).read_text(encoding="utf-8"))


def remote_versions(path):
    result = set()
    for row in Path(path).read_text(encoding="utf-8").splitlines():
        cols = row.split("|")
        if len(cols) >= 2:
            version = cols[1].strip().strip("`")
            if re.fullmatch(r"[0-9]{14}", version):
                require(version not in result, "duplicate remote version")
                result.add(version)
    return result


def validate_delta(root):
    before = remote_versions(root / "production-migration-list-before.txt")
    after = remote_versions(root / "production-migration-list-after.txt")
    require(len(before) == 525 and len(after) == 544, "incorrect remote ledger counts")
    require(before < after and after - before == VERSIONS, "unexpected migration delta")
    require(max(before) == "20261203090000" and max(after) == "20261214074500", "wrong ledger max")
    log = (root / "production-db-push-result.txt").read_text(encoding="utf-8")
    applied = re.findall(r"Applying migration ([0-9]{14})_[^\n]+\.sql", log)
    require(len(applied) == 19 and set(applied) == VERSIONS, "apply log differs from ledger")
    return before, after


def validate_ledger(root):
    before, after = validate_delta(root)
    provenance = load(root / "production-migration-provenance.json")
    records = load(root / "production-migration-applied-versions.json")
    require(provenance["status"] == "success" and provenance["workflow_run_id"] == ORIGINAL_RUN
            and provenance["workflow_run_attempt"] == "1" and provenance["core_commit_sha"] == ORIGINAL_SHA
            and provenance["production_project_ref"] == "tcxvcatsqqertcnycuop"
            and provenance["previous_production_max_version"] == max(before)
            and provenance["new_production_max_version"] == max(after), "wrong provenance identity")
    require(records == provenance["applied_versions"] and len(records) == 19
            and {row["version"] for row in records} == VERSIONS, "wrong applied-version artifact")
    report = (root / "production-migration-ledger-report.txt").read_text(encoding="utf-8").splitlines()
    required = {"Status: SUCCESS", "Local migration count: 558", "Remote migration count: 544",
                "Remote-history reconciliation count: 35", "Canonical-lineage reconciliation count: 30",
                "Latest remote version: 20261214074500"}
    require(required <= set(report) and report[-2:] == ["Pending append-only versions:", "none"],
            "original ledger reconciliation failed")
    freeze = load(root / "indusfood-freeze-before.json")
    require(freeze["releaseSha"] == ORIGINAL_SHA and 29482455 in freeze["updateRulesetIds"], "wrong original freeze")
    return after


def extract(archive, dest, names):
    # Extract only exact plain evidence filenames; never extract arbitrary paths.
    with ZipFile(archive) as bundle:
        for name in names:
            matching = [info for info in bundle.infolist() if info.filename == name]
            require(len(matching) == 1 and matching[0].file_size <= 10_000_000, "missing, duplicate or oversized " + name)
            (dest / name).write_bytes(bundle.read(matching[0]))


MIGRATION_RUN_CREATED = datetime(2026, 12, 14, 14, 5, 28, tzinfo=timezone.utc)


def parse_time(value):
    require(isinstance(value, str) and re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z", value), "invalid object timestamp")
    return datetime.fromisoformat(value[:-1] + "+00:00")


CHECK_KEYS = {"rollout_flags", "product_media_bucket", "product_media_objects"}
CHECK_STATES = {"verified", "restricted_observer_catalog_only"}


def validate_checks(checks):
    require(isinstance(checks, dict) and set(checks) == CHECK_KEYS and all(v in CHECK_STATES for v in checks.values()),
            "invalid row-level check statuses")
    return checks


def inventory(path):
    """Read the holds-SQL output: per-check status and, when storage.objects was readable, the inventory.

    Preservation-oriented when readable: at least 56 objects, exactly 56 older than the failed migration run,
    none of those modified since. A restricted catalog-only observer reports those row-level checks as
    restricted_observer_catalog_only; they are never reported as verified.
    """
    data = load(path)
    require(isinstance(data, dict) and set(data) == {"checks", "inventory"}, "invalid holds output")
    checks = validate_checks(data["checks"])
    mode = "full" if all(v == "verified" for v in checks.values()) else "restricted_observer_catalog_only"
    rows = data["inventory"]
    if checks["product_media_objects"] != "verified":
        require(rows is None, "inventory present although objects were not readable")
        return {"mode": mode, "checks": checks, "objectCount": None, "sha256": None}
    require(isinstance(rows, list) and len(rows) >= 56, "at least 56 product-media objects required")
    require(all(isinstance(row, dict) and set(row) == {"id", "name", "metadata", "created_at", "updated_at"}
                and isinstance(row["id"], str) and isinstance(row["name"], str) for row in rows),
            "invalid object inventory")
    require(len({row["id"] for row in rows}) == len({row["name"] for row in rows}) == len(rows),
            "duplicate object identity")
    original = [row for row in rows if parse_time(row["created_at"]) < MIGRATION_RUN_CREATED]
    require(len(original) == 56, "exactly 56 objects must pre-date the migration run")
    require(all(parse_time(row["updated_at"]) < MIGRATION_RUN_CREATED for row in original),
            "an original product-media object was modified during or after the migration run")
    rows = sorted(rows, key=lambda row: row["id"])
    digest = hashlib.sha256(json.dumps(rows, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
    return {"mode": mode, "checks": checks, "objectCount": len(rows), "sha256": digest}


def main():
    mode, *args = sys.argv[1:]
    if mode == "delta":
        validate_delta(Path(args[0]))
    elif mode == "original":
        archive, output = map(Path, args)
        require(hashlib.sha256(archive.read_bytes()).hexdigest() == ORIGINAL_DIGEST, "original archive digest mismatch")
        output.mkdir()
        extract(archive, output, ["production-migration-list-before.txt", "production-migration-list-after.txt",
                                 "production-db-push-result.txt", "production-migration-provenance.json",
                                 "production-migration-applied-versions.json", "production-migration-ledger-report.txt",
                                 "indusfood-freeze-before.json"])
        print("\n".join(sorted(validate_ledger(output))))
    elif mode == "inventory":
        print(json.dumps(inventory(Path(args[0]))))
    elif mode == "certificate":
        path, sha, run = args
        cert = load(path)
        require(cert["status"] == "PHASE_A_RECOVERY_CERTIFIED" and cert["releaseSha"] == sha
                and cert["recoveryRunId"] == run and cert["originalRunId"] == ORIGINAL_RUN
                and cert["originalSha"] == ORIGINAL_SHA and cert["originalArtifactId"] == ORIGINAL_ARTIFACT
                and cert["originalArchiveSha256"] == ORIGINAL_DIGEST
                and cert["projectRef"] == "tcxvcatsqqertcnycuop" and cert["freezeRulesetId"] == 29482455
                and cert["counts"] == EXPECTED_COUNTS and cert["latestVersion"] == "20261214074500"
                and cert["pending"] == 0 and cert["productionMutationPerformed"] is False
                and cert["schemaParity"] is True and cert["contractSmoke"] is True
                and cert["heldMutators"] == 18 and cert["publicationHeld"] is True
                and cert["publicationPosture"] == "authenticated_only"
                and set(cert["appliedVersions"]) == VERSIONS and len(cert["appliedVersions"]) == 19,
                "invalid recovery certificate")
        checks = validate_checks(cert["rowLevelChecks"])
        full = all(v == "verified" for v in checks.values())
        require(cert["verificationMode"] == ("full" if full else "restricted_observer_catalog_only"),
                "verification mode does not match row-level checks")
        if checks["product_media_objects"] == "verified":
            require(cert["preservedObjects"] == 56 and isinstance(cert["objectCount"], int) and cert["objectCount"] >= 56
                    and cert["postRunAdditions"] == cert["objectCount"] - 56
                    and re.fullmatch(r"[0-9a-f]{64}", str(cert["inventorySha256"])), "invalid object preservation evidence")
        else:
            require(cert["preservedObjects"] is None and cert["objectCount"] is None
                    and cert["postRunAdditions"] is None and cert["inventorySha256"] is None,
                    "object evidence claimed without row-level access")
    else:
        raise ValueError("unknown evidence mode")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, TypeError, OSError) as exc:
        sys.exit(f"PHASE_A_EVIDENCE_REJECTED: {exc}")
