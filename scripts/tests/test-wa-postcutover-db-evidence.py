#!/usr/bin/env python3
"""Offline regression tests for the scoped WA post-cutover evidence and pins."""
import copy
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("evidence", ROOT / "scripts/wa-postcutover-db-evidence.py")
evidence = importlib.util.module_from_spec(spec)
spec.loader.exec_module(evidence)

class EvidenceTest(unittest.TestCase):
    def setUp(self):
        before = sorted({str(20260101000000 + i) for i in range(543)} | {"20261214074500"})
        after = sorted(set(before) | evidence.VERSIONS)
        rows = [{"version": v} for v in sorted(evidence.VERSIONS)]
        def render(versions):
            return "\n".join(f" {v} | {v} | timestamp" for v in versions)
        self.fixture = {
            "production-migration-list-before.txt": render(before),
            "production-migration-list-after.txt": render(after),
            "production-db-push-result.txt": "\n".join(f"Applying migration {v}_test.sql..." for v in sorted(evidence.VERSIONS)),
            "production-migration-provenance.json": json.dumps({
                "status": "success", "workflow_run_id": "49574732406", "workflow_run_attempt": "2",
                "core_commit_sha": evidence.DB_SHA, "production_project_ref": "tcxvcatsqqertcnycuop",
                "previous_production_max_version": max(before), "new_production_max_version": max(after),
                "applied_versions": rows}),
            "production-migration-applied-versions.json": json.dumps(rows),
            "production-migration-ledger-report.txt": "\n".join([
                "Status: SUCCESS", "Local migration count: 560", "Remote migration count: 546",
                "Latest remote version: 20261215120000", "Pending append-only versions:", "none"]),
            "production-schema-semantic-diff.txt": "none\n",
            "production-contract-smoke.txt": "BEGIN\nDO\nROLLBACK\n",
        }

    def test_exact_delta(self):
        self.assertEqual(len(evidence.validate(self.fixture.__getitem__)), 546)

    def test_refuse_incorrect_evidence(self):
        mutations = [
            ("production-migration-list-after.txt", lambda s: s.replace("20261215103000", "20261215103001")),
            ("production-migration-list-after.txt", lambda s: s + "\n 20261215120000 | 20261215120000 | timestamp"),
            ("production-db-push-result.txt", lambda s: s.splitlines()[0]),
            ("production-migration-provenance.json", lambda s: s.replace('"workflow_run_attempt": "2"', '"workflow_run_attempt": "1"')),
            ("production-migration-provenance.json", lambda s: s.replace("tcxvcatsqqertcnycuop", "skhpmltfjgqitntkmclb")),
            ("production-migration-applied-versions.json", lambda s: "[]"),
            ("production-migration-ledger-report.txt", lambda s: s.replace("none", "20261216000000")),
            ("production-schema-semantic-diff.txt", lambda s: "unexpected drift"),
            ("production-contract-smoke.txt", lambda s: ""),
        ]
        for name, mutate in mutations:
            with self.subTest(name=name):
                broken = copy.deepcopy(self.fixture)
                broken[name] = mutate(broken[name])
                with self.assertRaises(ValueError):
                    evidence.validate(broken.__getitem__)

    def test_pins_and_candidate_closures(self):
        for fn, version, expected in (
            ("whatsapp-content-interpret", 29, "f66bfe516fe757a2244e2d55ab5ccccaba5566e156e06649bc22728ea1ac5e16"),
            ("whatsapp-packet-ai-worker", 31, "6809b969c34a2ad886d4c6058df8962a5965a8539eed3e07150c8dfd52144906"),
        ):
            with self.subTest(function=fn):
                pin = ROOT / f"scripts/lib/{fn}-v{version}-rollback-completion.json"
                data = json.loads(pin.read_text())
                self.assertEqual(data["function"], fn)
                self.assertEqual(data["liveVersion"], version)
                with tempfile.TemporaryDirectory() as tmp:
                    temp = Path(tmp)
                    funcs = temp / "functions"
                    funcs.mkdir()
                    for row in data["retrievedFiles"]:
                        target = funcs / row["path"]
                        target.parent.mkdir(parents=True, exist_ok=True)
                        target.write_bytes(subprocess.check_output([
                            "git", "show", f'{data["provenanceCommit"]}:supabase/functions/{row["path"]}'
                        ], cwd=ROOT))
                    metadata = temp / "metadata.json"
                    metadata.write_text(json.dumps({"version": version, "ezbr_sha256": data["liveBundleSha256"]}))
                    subprocess.run([
                        "python3", str(ROOT / "scripts/edge-function-rollback-completion.py"), "complete",
                        "--functions-root", str(funcs), "--pin", str(pin), "--live-metadata", str(metadata),
                        "--repo-root", str(ROOT), "--origins-out", str(temp / "origins.json")
                    ], check=True, cwd=ROOT)
                    def manifest(root):
                        return json.loads(subprocess.check_output([
                            "python3", str(ROOT / "scripts/edge-function-source-manifest.py"), str(root), fn
                        ], cwd=ROOT))
                    self.assertEqual(manifest(funcs)["closureSha256"], data["expectedClosureSha256"])
                    self.assertEqual(manifest(ROOT / "supabase/functions")["closureSha256"], expected)

if __name__ == "__main__":
    unittest.main()
