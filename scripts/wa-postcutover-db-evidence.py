#!/usr/bin/env python3
"""Check the exact successful #707/#708 deployment archive; no production access."""
import json
import re
import sys
from zipfile import ZipFile

VERSIONS = {"20261215103000", "20261215120000"}
DB_SHA = "4a204461f35db89db6c01582ca356d834d08b55f"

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

def validate(read):
    before = remote_versions(read("production-migration-list-before.txt"))
    after = remote_versions(read("production-migration-list-after.txt"))
    require(len(before) == 544 and len(after) == 546 and before < after
            and after - before == VERSIONS and max(before) == "20261214074500"
            and max(after) == "20261215120000", "incorrect migration delta")
    applied = re.findall(r"Applying migration ([0-9]{14})_[^\n]+\.sql", read("production-db-push-result.txt"))
    require(len(applied) == 2 and set(applied) == VERSIONS, "incorrect CLI apply delta")
    p = json.loads(read("production-migration-provenance.json"))
    require(p["status"] == "success" and p["workflow_run_id"] == "49574732406"
            and p["workflow_run_attempt"] == "2" and p["core_commit_sha"] == DB_SHA
            and p["production_project_ref"] == "tcxvcatsqqertcnycuop"
            and p["previous_production_max_version"] == max(before)
            and p["new_production_max_version"] == max(after), "wrong deployment provenance")
    rows = json.loads(read("production-migration-applied-versions.json"))
    require(rows == p["applied_versions"] and len(rows) == 2
            and {r["version"] for r in rows} == VERSIONS, "wrong applied-version records")
    report = read("production-migration-ledger-report.txt").splitlines()
    require({"Status: SUCCESS", "Local migration count: 560", "Remote migration count: 546",
             "Latest remote version: 20261215120000"} <= set(report)
            and report[-2:] == ["Pending append-only versions:", "none"], "ledger not reconciled")
    require(read("production-schema-semantic-diff.txt").strip() == "none"
            and bool(read("production-contract-smoke.txt").strip()), "missing successful contract evidence")
    return sorted(after)

def main(path):
    with ZipFile(path) as archive:
        def read(name):
            matches = [i for i in archive.infolist() if i.filename == name]
            require(len(matches) == 1 and matches[0].file_size <= 10_000_000, "missing, duplicate or oversized evidence: " + name)
            return archive.read(matches[0]).decode("utf-8")
        print("\n".join(validate(read)))

if __name__ == "__main__":
    try:
        main(sys.argv[1])
    except (ValueError, KeyError, TypeError, OSError) as exc:
        sys.exit(f"WA_DB_EVIDENCE_REJECTED: {exc}")
