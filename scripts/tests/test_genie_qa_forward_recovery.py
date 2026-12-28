#!/usr/bin/env python3
"""Offline forward recovery controls; never connect to a database."""
import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOW = ROOT / ".github/workflows/genie-qa-canonical-bootstrap.yml"
VALIDATOR = ROOT / "scripts/genie-qa/verify_protected_workflow.rb"


class ForwardRecoveryTests(unittest.TestCase):
    def test_scripts_parse(self):
        for name in ("capture_forward_backup.sh", "forward_preservation.sh", "install_pg17_client.sh"):
            subprocess.run(["bash", "-n", str(ROOT / "scripts/genie-qa" / name)], check=True)

    def test_workflow_protection_rejects_missing_backup(self):
        raw = WORKFLOW.read_text()
        mutations = [
            ("if-no-files-found: error", "if-no-files-found: warn"),
            ("runs-on: ubuntu-24.04", "runs-on: ubuntu-latest"),
            ("env -u GENIE_QA_DATABASE_URL -u GENIE_QA_CA_CERT_PEM bash scripts/genie-qa/install_pg17_client.sh", "true"),
            ("backup.tar.gpg.sha256", "database.dump"),
            ("QA_REVIEWED_BASELINE_CHANGED", "QA_REVIEWED_BASELINE_IGNORED"),
            ("bash scripts/genie-qa/capture_forward_backup.sh", "true"),
            ("permissions:\n", "continue-on-error: true\npermissions:\n"),
            ("  schema:\n", "  schema:\n    continue-on-error: true\n"),
            ("id: forward_backup_upload\n", "id: forward_backup_upload\n        continue-on-error: true\n"),
            ("- name: Capture encrypted QA recovery archive and preservation baseline\n",
             "- name: Capture encrypted QA recovery archive and preservation baseline\n        continue-on-error: true\n"),
            ("- name: Verify recovery archive retention and unchanged protected data\n",
             "- name: Verify recovery archive retention and unchanged protected data\n        continue-on-error: true\n"),
            ("- name: Verify protected data survived forward apply\n",
             "- name: Verify protected data survived forward apply\n        continue-on-error: true\n"),
            ("        id: forward_apply\n", ""),
            ("id: forward_apply\n", "id: renamed_apply\n"),
            (" || steps.forward_apply.outcome == 'cancelled'", ""),
            ("steps.forward_apply.outcome == 'cancelled'", "steps.forward_apply.outcome == 'skipped'"),
            ('test "$actual" = "$GENIE_QA_VERIFIED_STATE_SHA256" ||',
             "true ||"),
            ('actual="$(sha256sum "$RUNNER_TEMP/qa-preservation-before.json" | cut -d \' \' -f1)"',
             'actual="$GENIE_QA_VERIFIED_STATE_SHA256"'),
            ('if [[ "$GENIE_QA_RUN_MODE" == apply-forward ]]; then',
             'if [[ "$GENIE_QA_RUN_MODE" == preflight-forward ]]; then'),
            ('[[ "$QA_ARTIFACT_ID" =~ ^[1-9][0-9]*$ ]] ||', "true ||"),
            ('[[ "$QA_ARTIFACT_DIGEST" =~ ^(sha256:)?[0-9a-f]{64}$ ]] ||', "true ||"),
            ("id: forward_backup_upload", "id: renamed_upload"),
            ("GENIE_QA_PRESERVATION_ALLOW_ADDED_COLUMNS: 'true'", "GENIE_QA_PRESERVATION_UNUSED: 'true'"),
        ]
        with tempfile.TemporaryDirectory() as folder:
            target = pathlib.Path(folder) / "workflow.yml"
            target.write_text(raw)
            accepted = subprocess.run(["ruby", str(VALIDATOR), str(target)], capture_output=True, text=True)
            self.assertEqual(accepted.returncode, 0, accepted.stderr)
            self.assertIn("GENIE_QA_PROTECTED_WORKFLOW_PASS", accepted.stdout)
            for before, after in mutations:
                with self.subTest(before=before):
                    self.assertIn(before, raw)
                    target.write_text(raw.replace(before, after, 1))
                    result = subprocess.run(["ruby", str(VALIDATOR), str(target)], capture_output=True, text=True)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("GENIE_QA_WORKFLOW_DENIED", result.stderr)

    def test_projection_covers_every_protected_table(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("projection", ROOT / "scripts/genie-qa/preservation_projection.py")
        projection = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(projection)
        census = (ROOT / "scripts/genie-qa/forward_preservation.sql").read_text()
        names = projection.tables(census)
        self.assertEqual(len(names), 17)
        columns = {name: ["id"] for name in names}
        projected = projection.project(census, columns)
        self.assertEqual(projected.count("e.key = ANY(ARRAY['id'])"), 34)
        self.assertIn("BEGIN READ ONLY;", projected)
        for bad in ({**columns, names[0]: []}, {**columns, names[0]: ["a'b"]},
                    {name: ["id"] for name in names[1:]}):
            with self.assertRaises(ValueError):
                projection.project(census, bad)

    def test_dropped_or_renamed_column_is_reported_without_rows(self):
        script = ROOT / "scripts/genie-qa/preservation_projection.py"
        with tempfile.TemporaryDirectory() as folder:
            recorded = pathlib.Path(folder) / "recorded.json"
            current = pathlib.Path(folder) / "current.json"
            recorded.write_text('{"public.t": ["id", "name"]}')
            for now, ok in (('["id", "name", "added"]', True), ('["id"]', False), ('["id", "title"]', False)):
                with self.subTest(now=now):
                    current.write_text('{"public.t": %s}' % now)
                    result = subprocess.run(["python3", str(script), "check-columns", str(recorded), str(current)],
                                            capture_output=True, text=True)
                    self.assertEqual(result.returncode == 0, ok, result.stderr)
                    if not ok:
                        self.assertIn("public.t.name", result.stderr)

    def test_forward_preflight_is_direct_only_and_nonmutating(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("qa_target", ROOT / "scripts/genie-qa/verify_qa_target.py")
        guard = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(guard)
        env = {
            "GENIE_QA_PROJECT_REF": guard.QA_PROJECT_REF,
            "GENIE_QA_RUN_MODE": "preflight-forward",
            "GENIE_QA_EXPECTED_SHA": "a" * 40,
            "GENIE_QA_CHANGE_REFERENCE": "Core#495/Buyer#74 forward preflight",
            "GENIE_QA_DATABASE_URL": "postgresql://postgres:synthetic@db." + guard.QA_PROJECT_REF + ".supabase.co:5432/postgres",
            "GENIE_QA_FORWARD_LEDGER_COUNT": "516",
            "GENIE_QA_FORWARD_LEDGER_MAX": "20261119200100",
            "GENIE_QA_FORWARD_TOTAL": "533",
        }
        guard.validate_invocation(env)
        with self.assertRaises(ValueError):
            guard.validate_invocation({**env, "GENIE_QA_FORWARD_LEDGER_COUNT": ""})
        with self.assertRaises(ValueError):
            guard.validate_invocation({**env, "GENIE_QA_RUN_MODE": "apply-forward",
                "GENIE_QA_APPROVAL_PHRASE": guard.FORWARD_APPROVAL_PHRASE})
