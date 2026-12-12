"""Offline validation of the held-only staging and release boundary."""
import importlib.util
from pathlib import Path
import tempfile
import unittest
ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("stage", ROOT / "scripts/genie-qa/stage_wa18_held.py")
STAGE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(STAGE)
SOURCE = ROOT / "supabase/functions/submit-central-scan"

class HeldReleaseTests(unittest.TestCase):
    def test_exact_overlay(self):
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "target"
            STAGE.stage(SOURCE, target)
            dest = target / "supabase/functions/submit-central-scan"
            text = (dest / "index.ts").read_text()
            self.assertEqual(text.replace(STAGE.HOLD, STAGE.ENTRY), (SOURCE / "index.ts").read_text())
            self.assertEqual(text.count("serve("), 1)
            self.assertTrue(text.rstrip().endswith("serve(() => handleHeldScanRequest());"))
            for name in ("centralTransport.ts", "proof.ts"):
                self.assertEqual((dest / name).read_bytes(), (SOURCE / name).read_bytes())
            self.assertEqual((target / "supabase/config.toml").read_text(),
                'project_id = "skhpmltfjgqitntkmclb"\n[functions.submit-central-scan]\nverify_jwt = true\n')

    def test_drift_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "source"
            source.mkdir()
            (source / "index.ts").write_text("serve(handleScanRequest);")
            with self.assertRaises(ValueError):
                STAGE.stage(source, Path(tmp) / "target")

    def test_boundary(self):
        text = (ROOT / "scripts/genie-qa/wa18_held_release.sh").read_text()
        wf = (ROOT / ".github/workflows/genie-qa-wa18-held-edge-release.yml").read_text()
        self.assertEqual(text.count("functions deploy"), 1)
        self.assertIn("functions deploy submit-central-scan", text)
        for forbidden in ("secrets set", "db push", "--no-verify-jwt"):
            self.assertNotIn(forbidden, text)
        for required in ('test "$QA_PROJECT_REF" = skhpmltfjgqitntkmclb',
                'test "$source_sha" = "$EXPECTED_SOURCE_SHA256"',
                'test "$inventory_sha" = "$EXPECTED_INVENTORY_SHA256"',
                'cmp -s "$private/source.json" "$private/readback.json"',
                'cmp -s "$private/before.json" "$private/others.json"',
                "dineshmutrejabackup-cmd"):
            self.assertIn(required, text)
        self.assertIn("options: [preflight, deploy-held]", wf)
        self.assertIn("environment: genie-qa-bootstrap", wf)
        self.assertNotIn("pull_request:", wf)
        self.assertNotIn("push:", wf)
