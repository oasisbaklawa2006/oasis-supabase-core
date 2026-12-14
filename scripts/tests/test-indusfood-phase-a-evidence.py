#!/usr/bin/env python3
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location("phase_a", Path(__file__).resolve().parents[1] / "check-indusfood-phase-a-evidence.py")
phase_a = importlib.util.module_from_spec(spec)
spec.loader.exec_module(phase_a)


class EvidenceTests(unittest.TestCase):
    def test_exact_ledger(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            before = {str(20260101000000 + n) for n in range(524)} | {"20261203090000"}
            after = before | phase_a.VERSIONS
            for suffix, values in (("before", before), ("after", after)):
                (root / f"production-migration-list-{suffix}.txt").write_text("\n".join(f"`{v}` | `{v}` | time" for v in sorted(values)))
            (root / "production-db-push-result.txt").write_text("\n".join(f"Applying migration {v}_test.sql..." for v in sorted(phase_a.VERSIONS)))
            records = [{"version": v} for v in sorted(phase_a.VERSIONS)]
            (root / "production-migration-applied-versions.json").write_text(json.dumps(records))
            (root / "production-migration-provenance.json").write_text(json.dumps({
                "status": "success", "workflow_run_id": phase_a.ORIGINAL_RUN, "workflow_run_attempt": "1",
                "core_commit_sha": phase_a.ORIGINAL_SHA, "production_project_ref": "tcxvcatsqqertcnycuop",
                "previous_production_max_version": "20261203090000", "new_production_max_version": "20261214074500",
                "applied_versions": records}))
            (root / "production-migration-ledger-report.txt").write_text(
                "Status: SUCCESS\nLocal migration count: 558\nRemote migration count: 544\n"
                "Remote-history reconciliation count: 35\nCanonical-lineage reconciliation count: 30\n"
                "Latest remote version: 20261214074500\nPending append-only versions:\nnone\n")
            (root / "indusfood-freeze-before.json").write_text(json.dumps({"releaseSha": phase_a.ORIGINAL_SHA, "updateRulesetIds": [29482455]}))
            self.assertEqual(phase_a.validate_ledger(root), after)
            (root / "production-migration-list-after.txt").write_text("\n".join(f"{v} | {v} | time" for v in sorted(after - {min(phase_a.VERSIONS)})))
            with self.assertRaises(ValueError):
                phase_a.validate_ledger(root)

    def test_object_inventory_identity(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "objects.json"
            rows = [{"id": str(n), "name": f"object{n}", "metadata": {"size": n}} for n in range(56)]
            path.write_text(json.dumps(rows))
            self.assertEqual(len(phase_a.inventory(path)), 56)
            rows[-1]["id"] = rows[0]["id"]
            path.write_text(json.dumps(rows))
            with self.assertRaises(ValueError):
                phase_a.inventory(path)


if __name__ == "__main__":
    unittest.main()
