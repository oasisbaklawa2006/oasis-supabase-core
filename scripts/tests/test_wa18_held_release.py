"""Offline validation of the held-only staging and release boundary."""
import importlib.util
import json
import subprocess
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

    def test_approval_rejects_edits_and_missing_timestamps(self):
        script = (ROOT / "scripts/genie-qa/wa18_held_release.sh").read_text(encoding="utf-8")
        start = script.index("validate_approval() {")
        end = script.index("\n}", start) + 2
        guard = script[start:end]
        body = "WA18-QA-HELD-DEPLOY-APPROVED\nmain=test\nsource=test\ninventory=test"
        comment = {
            "user": {"login": "dineshmutrejabackup-cmd"},
            "issue_url": "https://api.github.com/repos/oasisbaklawa2006/oasis-supabase-core/issues/495",
            "body": body,
            "created_at": "2026-12-12T06:00:00Z",
            "updated_at": "2026-12-12T06:00:00Z",
        }
        cases = [
            ("unedited", comment, True),
            ("edited", {**comment, "updated_at": "2026-12-12T06:01:00Z"}, False),
            ("missing", {k: v for k, v in comment.items() if k not in ("created_at", "updated_at")}, False),
            ("null", {**comment, "created_at": None, "updated_at": None}, False),
            ("empty", {**comment, "created_at": "", "updated_at": ""}, False),
            ("wrong owner", {**comment, "user": {"login": "other"}}, False),
            ("wrong issue", {**comment, "issue_url": "other"}, False),
            ("wrong binding", {**comment, "body": body + "\nextra"}, False),
        ]
        for name, evidence, expected in cases:
            with self.subTest(name=name):
                result = subprocess.run(
                    ["bash", "-c", guard + '\napproval="$1"\nvalidate_approval', "test", body],
                    input=json.dumps(evidence), capture_output=True, text=True,
                    check=False, timeout=10,
                )
                self.assertEqual(result.returncode == 0, expected, result.stderr)

    def test_staged_entrypoint_executes_held_response_offline(self):
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "target"
            STAGE.stage(SOURCE, target)
            dest = target / "supabase/functions/submit-central-scan"
            # Run the actual staged entrypoint as main with a fake HTTP listener.
            # The canonical modules remain present; all downstream access is trapped.
            server = dest / "test-server.ts"
            server.write_text("""export async function serve(handler) {
  let downstreamCalls = 0;
  Deno.env.get = () => { downstreamCalls++; throw new Error("unexpected env access"); };
  globalThis.fetch = () => { downstreamCalls++; throw new Error("unexpected fetch"); };
  globalThis.wa18ClientCalls = 0;
  for (const method of ["GET", "POST", "OPTIONS"]) {
    const request = new Request("https://offline.invalid/scan", {
      method, headers: {authorization: "Bearer offline-test", "content-type": "application/json"},
      ...(method === "POST" ? {body: JSON.stringify({action: "submit", idempotency_key: "offline-test", payload: {}})} : {}),
    });
    const response = await handler(request);
    if (response.status !== 503 || response.headers.get("cache-control") !== "no-store" ||
        response.headers.get("content-type") !== "application/json") throw new Error("held HTTP contract changed");
    const body = await response.json();
    if (body.ok !== false || body.error !== "qa_commissioning_held") throw new Error("held body changed");
  }
  if (downstreamCalls !== 0 || globalThis.wa18ClientCalls !== 0) throw new Error("held downstream access");
  console.log("WA18_OFFLINE_HELD_RUNTIME_PASS");
}
""", encoding="utf-8")
            client = dest / "test-client.ts"
            client.write_text("""export function createClient() {
  globalThis.wa18ClientCalls++;
  throw new Error("unexpected client or ledger access");
}
""", encoding="utf-8")
            import_map = dest / "test-import-map.json"
            import_map.write_text(json.dumps({"imports": {
                "https://deno.land/std@0.224.0/http/server.ts": "./test-server.ts",
                "npm:@supabase/supabase-js@2.49.10": "./test-client.ts",
            }}), encoding="utf-8")
            result = subprocess.run(
                ["deno", "run", "--no-config", "--no-lock", "--no-remote", "--no-npm",
                 "--no-prompt", "--import-map", str(import_map), str(dest / "index.ts")],
                cwd=tmp, capture_output=True, text=True, check=False, timeout=30,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.splitlines(), ["WA18_OFFLINE_HELD_RUNTIME_PASS"])
