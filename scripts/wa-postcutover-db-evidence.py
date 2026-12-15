#!/usr/bin/env python3
"""Validate the pinned #707/#708 and #711 deployment archives; no production access."""
import json
import re
import sys
from zipfile import ZipFile

VERSIONS = {"20261215103000", "20261215120000"}
DB_SHA = "4a204461f35db89db6c01582ca356d834d08b55f"
SUCCESSOR_SHA = "d0a68796009538aec157118053789304eb19e1a2"
SUCCESSOR_VERSION = "20261215140000"

def require(ok, message):
    if not ok:
        raise ValueError(message)

def remote_versions(text):
    versions = []
    for line in text.splitlines():
        cols = line.split("|")
        if len(cols) >= 2 and re.fullmatch(r"[0-9]{14}", cols[1].strip().strip(chr(96))):
            versions.append(cols[1].strip().strip(chr(96)))
    require(len(set(versions)) == len(versions), "duplicate remote version")
    return set(versions)

def validate(read, *, successor=False, previous=None):
    versions = {SUCCESSOR_VERSION} if successor else VERSIONS
    before_count, after_count = (546, 547) if successor else (544, 546)
    before_max, after_max = ("20261215120000", SUCCESSOR_VERSION) if successor else ("20261214074500", "20261215120000")
    run, attempt, sha = ("49617277357", "1", SUCCESSOR_SHA) if successor else ("49574732406", "2", DB_SHA)
    canonical = 561 if successor else 560
    before = remote_versions(read("production-migration-list-before.txt"))
    after = remote_versions(read("production-migration-list-after.txt"))
    require(len(before) == before_count and len(after) == after_count and before < after
            and after - before == versions and max(before) == before_max
            and max(after) == after_max, "incorrect migration delta")
    if successor:
        require(previous is not None and before == set(previous), "deployment ledger chain discontinuity")
    applied = re.findall(r"Applying migration ([0-9]{14})_[^\n]+\.sql", read("production-db-push-result.txt"))
    require(len(applied) == len(versions) and set(applied) == versions, "incorrect CLI apply delta")
    p = json.loads(read("production-migration-provenance.json"))
    require(p["status"] == "success" and p["workflow_run_id"] == run
            and p["workflow_run_attempt"] == attempt and p["core_commit_sha"] == sha
            and p["production_project_ref"] == "tcxvcatsqqertcnycuop"
            and p["previous_production_max_version"] == max(before)
            and p["new_production_max_version"] == max(after), "wrong deployment provenance")
    rows = json.loads(read("production-migration-applied-versions.json"))
    require(rows == p["applied_versions"] and len(rows) == len(versions)
            and {r["version"] for r in rows} == versions, "wrong applied-version records")
    if successor:
        require(rows == [{"version": SUCCESSOR_VERSION, "filename": "20261215140000_3pgs_p1_authority_fixes.sql",
                          "core_commit_sha": SUCCESSOR_SHA, "originating_pr": "711"}], "incorrect successor source identity")
    report = read("production-migration-ledger-report.txt").splitlines()
    require({"Status: SUCCESS", f"Local migration count: {canonical}", f"Remote migration count: {after_count}",
             f"Latest remote version: {after_max}"} <= set(report)
            and report[-2:] == ["Pending append-only versions:", "none"], "ledger not reconciled")
    require(read("production-schema-semantic-diff.txt").strip() == "none"
            and bool(read("production-contract-smoke.txt").strip()), "missing successful contract evidence")
    return sorted(after)

def archive_versions(path, *, successor=False, previous=None):
    with ZipFile(path) as archive:
        def read(name):
            matches = [i for i in archive.infolist() if i.filename == name]
            require(len(matches) == 1 and matches[0].file_size <= 10_000_000, "missing, duplicate or oversized evidence: " + name)
            return archive.read(matches[0]).decode("utf-8")
        return validate(read, successor=successor, previous=previous)

def main(original, successor):
    previous = archive_versions(original)
    print("\n".join(archive_versions(successor, successor=True, previous=previous)))

if __name__ == "__main__":
    try:
        require(len(sys.argv) == 3, "both pinned deployment archives required")
        main(sys.argv[1], sys.argv[2])
    except (ValueError, KeyError, TypeError, OSError) as exc:
        sys.exit(f"WA_DB_EVIDENCE_REJECTED: {exc}")
