#!/usr/bin/env python3
"""Validate the reviewed, ordered WA deployment evidence chain without production access.

Append a reviewed pin after each authorized migration release. Never auto-select an
artifact or a run supplied at dispatch. Historical entries remain immutable.
"""
import json
import re
import sys
from zipfile import BadZipFile, ZipFile

# Single source of truth shared by issuance, verification and archive validation.
PINS = (
    {
        "sha": "4a204461f35db89db6c01582ca356d834d08b55f",
        "run": 49574732406,
        "attempt": 2,
        "job": 152682653080,
        "artifact": 16900468776,
        "digest": "1e101ef95667fba1e1f6af58133eca5ea37382cb22cf5f987f92dc23866adc0a",
        "before_count": 544,
        "before_version": "20261214074500",
        "canonical_count": 560,
        "remote_count": 546,
        "latest_version": "20261215120000",
        "versions": ["20261215103000", "20261215120000"],
    },
    {
        "sha": "d0a68796009538aec157118053789304eb19e1a2",
        "run": 49617277357,
        "attempt": 1,
        "job": 152807121799,
        "artifact": 16916972978,
        "digest": "1d45d17b35fa53525f7cf7b8de93c9baf3ee4957394ffcc4ee79375879643a36",
        "before_count": 546,
        "before_version": "20261215120000",
        "canonical_count": 561,
        "remote_count": 547,
        "latest_version": "20261215140000",
        "versions": ["20261215140000"],
    },
)


def require(ok, message):
    if not ok:
        raise ValueError(message)


def validate_pins(pins):
    require(bool(pins), "empty deployment chain")
    for index, pin in enumerate(pins):
        require(re.fullmatch(r"[0-9a-f]{40}", pin["sha"])
                and re.fullmatch(r"[0-9a-f]{64}", pin["digest"]),
                "invalid deployment hash")
        require(all(type(pin[k]) is int and pin[k] > 0
                    for k in ("run", "attempt", "job", "artifact", "before_count",
                              "canonical_count", "remote_count")),
                "invalid deployment metadata")
        versions = pin["versions"]
        require(bool(versions) and sorted(set(versions)) == versions
                and all(re.fullmatch(r"[0-9]{14}", v) for v in versions)
                and re.fullmatch(r"[0-9]{14}", pin["before_version"])
                and pin["before_version"] < versions[0]
                and pin["latest_version"] == versions[-1]
                and pin["remote_count"] == pin["before_count"] + len(versions),
                "invalid pinned migration delta")
        if index:
            previous = pins[index - 1]
            require(pin["before_count"] == previous["remote_count"]
                    and pin["before_version"] == previous["latest_version"]
                    and pin["canonical_count"] == previous["canonical_count"] + len(versions),
                    "noncontiguous deployment pins")
    for key in ("sha", "run", "job", "artifact", "digest"):
        require(len({pin[key] for pin in pins}) == len(pins),
                "duplicate deployment pin: " + key)


def remote_versions(text):
    versions = []
    for line in text.splitlines():
        cols = line.split("|")
        if len(cols) >= 2 and re.fullmatch(r"[0-9]{14}", cols[1].strip().strip(chr(96))):
            versions.append(cols[1].strip().strip(chr(96)))
    require(len(set(versions)) == len(versions), "duplicate remote version")
    return set(versions)


def validate(read, pin):
    before = remote_versions(read("production-migration-list-before.txt"))
    after = remote_versions(read("production-migration-list-after.txt"))
    versions = set(pin["versions"])
    require(len(before) == pin["before_count"] and len(after) == pin["remote_count"]
            and before < after and after - before == versions
            and max(before) == pin["before_version"]
            and max(after) == pin["latest_version"], "incorrect migration delta")
    applied = re.findall(r"Applying migration ([0-9]{14})_[^\n]+\.sql",
                         read("production-db-push-result.txt"))
    require(len(applied) == len(versions) and set(applied) == versions, "incorrect CLI apply delta")
    p = json.loads(read("production-migration-provenance.json"))
    require(p["status"] == "success" and p["workflow_run_id"] == str(pin["run"])
            and p["workflow_run_attempt"] == str(pin["attempt"]) and p["core_commit_sha"] == pin["sha"]
            and p["production_project_ref"] == "tcxvcatsqqertcnycuop"
            and p["previous_production_max_version"] == max(before)
            and p["new_production_max_version"] == max(after), "wrong deployment provenance")
    rows = json.loads(read("production-migration-applied-versions.json"))
    require(rows == p["applied_versions"] and len(rows) == len(versions)
            and {r["version"] for r in rows} == versions, "wrong applied-version records")
    report = read("production-migration-ledger-report.txt").splitlines()
    require({"Status: SUCCESS", f"Local migration count: {pin['canonical_count']}",
             f"Remote migration count: {pin['remote_count']}",
             f"Latest remote version: {pin['latest_version']}"} <= set(report)
            and report[-2:] == ["Pending append-only versions:", "none"], "ledger not reconciled")
    require(read("production-schema-semantic-diff.txt").strip() == "none"
            and bool(read("production-contract-smoke.txt").strip()), "missing successful contract evidence")
    return before, after


def verify_continuity(previous, before):
    if previous is not None:
        require(previous == before, "deployment ledger continuity mismatch")


def read_archive(path, pin):
    with ZipFile(path) as archive:
        def read(name):
            matches = [i for i in archive.infolist() if i.filename == name]
            require(len(matches) == 1 and matches[0].file_size <= 10_000_000,
                    "missing, duplicate or oversized evidence: " + name)
            return archive.read(matches[0]).decode("utf-8")
        return validate(read, pin)


def main(args):
    validate_pins(PINS)
    if args == ["--pins"]:
        print(json.dumps(PINS))
        return
    require(len(args) == len(PINS), "exact reviewed deployment archives required in order")
    previous = None
    for path, pin in zip(args, PINS):
        before, after = read_archive(path, pin)
        verify_continuity(previous, before)
        previous = after
    print("\n".join(sorted(previous)))


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (ValueError, KeyError, TypeError, OSError, BadZipFile) as exc:
        sys.exit(f"WA_DB_EVIDENCE_REJECTED: {exc}")
