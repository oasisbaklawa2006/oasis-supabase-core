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
    @staticmethod
    def fixture(pin, before):
        after = sorted(set(before) | set(pin["versions"]))
        rows = [{"version": v} for v in pin["versions"]]

        def render(versions):
            return "\n".join(f" {v} | {v} | timestamp" for v in versions)

        return {
            "production-migration-list-before.txt": render(before),
            "production-migration-list-after.txt": render(after),
            "production-db-push-result.txt": "\n".join(
                f"Applying migration {v}_test.sql..." for v in pin["versions"]),
            "production-migration-provenance.json": json.dumps({
                "status": "success", "workflow_run_id": str(pin["run"]),
                "workflow_run_attempt": str(pin["attempt"]), "core_commit_sha": pin["sha"],
                "production_project_ref": "tcxvcatsqqertcnycuop",
                "previous_production_max_version": max(before), "new_production_max_version": max(after),
                "applied_versions": rows}),
            "production-migration-applied-versions.json": json.dumps(rows),
            "production-migration-ledger-report.txt": "\n".join([
                "Status: SUCCESS", f"Local migration count: {pin['canonical_count']}",
                f"Remote migration count: {pin['remote_count']}",
                f"Latest remote version: {pin['latest_version']}", "Pending append-only versions:", "none"]),
            "production-schema-semantic-diff.txt": "none\n",
            "production-contract-smoke.txt": "BEGIN\nDO\nROLLBACK\n",
        }

    def setUp(self):
        self.before = sorted({str(20260101000000 + i) for i in range(543)} | {"20261214074500"})
        self.old, self.current = evidence.PINS[:2]
        self.original = self.fixture(self.old, self.before)
        self.old_after = sorted(set(self.before) | set(self.old["versions"]))
        self.latest = self.fixture(self.current, self.old_after)

    def test_exact_delta_and_continuity(self):
        evidence.validate_pins(evidence.PINS)
        _, after_old = evidence.validate(self.original.__getitem__, self.old)
        before_new, after_new = evidence.validate(self.latest.__getitem__, self.current)
        evidence.verify_continuity(after_old, before_new)
        self.assertEqual(len(after_old), 546)
        self.assertEqual(len(after_new), 547)
        self.assertEqual(after_new - after_old, {"20261215140000"})
        self.assertEqual(self.current["canonical_count"], 561)
        self.assertEqual(self.current["run"], 49617277357)
        self.assertEqual(self.current["artifact"], 16916972978)
        self.assertEqual(self.current["attempt"], 1)

    def test_refuse_discontinuous_ledger_even_when_delta_counts_match(self):
        alternate = sorted(set(self.old_after) - {self.before[0]} | {"20260102000000"})
        altered = self.fixture(self.current, alternate)
        before_new, _ = evidence.validate(altered.__getitem__, self.current)
        with self.assertRaisesRegex(ValueError, "continuity mismatch"):
            evidence.verify_continuity(set(self.old_after), before_new)

    def test_refuse_bad_pins(self):
        for key, value in (("before_count", 545), ("canonical_count", 562),
                           ("before_version", "20261215110000"), ("artifact", self.old["artifact"]),
                           ("sha", self.old["sha"]), ("digest", "bad")):
            with self.subTest(key=key):
                broken = copy.deepcopy(self.current)
                broken[key] = value
                with self.assertRaises(ValueError):
                    evidence.validate_pins((self.old, broken))

    def test_refuse_incorrect_evidence(self):
        for pin, fixture in ((self.old, self.original), (self.current, self.latest)):
            version = pin["latest_version"]
            mutations = [
                ("production-migration-list-after.txt", lambda s: s.replace(version, "20261216000000")),
                ("production-migration-list-after.txt", lambda s: s + f"\n {version} | {version} | timestamp"),
                ("production-db-push-result.txt", lambda s: ""),
                ("production-migration-provenance.json", lambda s: s.replace(
                    f'"workflow_run_attempt": "{pin["attempt"]}"', '"workflow_run_attempt": "99"')),
                ("production-migration-provenance.json", lambda s: s.replace(str(pin["run"]), "999")),
                ("production-migration-provenance.json", lambda s: s.replace(pin["sha"], "0" * 40)),
                ("production-migration-provenance.json", lambda s: s.replace("tcxvcatsqqertcnycuop", "skhpmltfjgqitntkmclb")),
                ("production-migration-applied-versions.json", lambda s: "[]"),
                ("production-migration-ledger-report.txt", lambda s: s.replace("none", "20261216000000")),
                ("production-schema-semantic-diff.txt", lambda s: "unexpected drift"),
                ("production-contract-smoke.txt", lambda s: ""),
            ]
            for name, mutate in mutations:
                with self.subTest(run=pin["run"], name=name):
                    broken = copy.deepcopy(fixture)
                    broken[name] = mutate(broken[name])
                    with self.assertRaises(ValueError):
                        evidence.validate(broken.__getitem__, pin)

    def test_archive_chain_cli_refuses_missing_or_reversed_archives(self):
        from zipfile import ZipFile
        with tempfile.TemporaryDirectory() as tmp:
            paths = []
            before = self.before
            for index, pin in enumerate(evidence.PINS):
                fixture = self.fixture(pin, before)
                before = sorted(set(before) | set(pin["versions"]))
                path = Path(tmp) / f"deployment-{index}.zip"
                with ZipFile(path, "w") as archive:
                    for name, content in fixture.items():
                        archive.writestr(name, content)
                paths.append(str(path))
            command = ["python3", str(ROOT / "scripts/wa-postcutover-db-evidence.py")]
            actual = subprocess.check_output(command + paths, text=True).splitlines()
            self.assertEqual(actual, before)
            self.assertEqual(len(actual), evidence.PINS[-1]["remote_count"])
            for invalid in (paths[:1], list(reversed(paths)), paths + paths[:1]):
                result = subprocess.run(command + invalid, capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("WA_DB_EVIDENCE_REJECTED", result.stderr)

    def test_pins_and_candidate_closures(self):
        for fn, historical_version, version, expected in (
            ("whatsapp-content-interpret", 29, 37, "f66bfe516fe757a2244e2d55ab5ccccaba5566e156e06649bc22728ea1ac5e16"),
            ("whatsapp-packet-ai-worker", 31, 39, "a14d68256bb290b05f908e7fa54c710be079d24da9dd883ce28afae9e466e6cf"),
            ("whatsapp-packet-ai-consumer", None, 24, "f4aa0fa76c3bfd81a04e18cca1e700ba15524e33275ec02c574690c13f08eb0b"),
        ):
            with self.subTest(function=fn):
                pin = ROOT / f"scripts/lib/{fn}-v{version}-rollback-completion.json"
                data = json.loads(pin.read_text())
                self.assertEqual(data["function"], fn)
                self.assertEqual(data["liveVersion"], version)
                if historical_version is not None:
                    historical = json.loads((ROOT / f"scripts/lib/{fn}-v{historical_version}-rollback-completion.json").read_text())
                    for key in ("liveBundleSha256", "provenanceCommit", "expectedClosureSha256", "retrievedFiles", "completions"):
                        self.assertEqual(data[key], historical[key])
                else:
                    self.assertEqual(data["liveBundleSha256"], "f0eb2d130beb00973ea42fca4bf968c2ed6e223c20a3d8bb21fad41b9a3edca3")
                    self.assertEqual(data["expectedClosureSha256"], "40b47f986850a65f4bfb59d4837940d51218a75803351dce649a0e02561013cb")
                    self.assertNotEqual(data["expectedClosureSha256"], expected)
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
