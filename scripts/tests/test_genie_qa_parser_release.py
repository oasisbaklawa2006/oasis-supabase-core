import datetime as dt
import hashlib
import contextlib
import io
import json
import os
import tempfile
import sys
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "genie-qa"))
import parser_release_inventory as inv
import parser_authenticated_smoke as smoke
import parser_preservation as preservation
import parser_window as window
import parser_budget_upgrade as upgrade
import parser_smoke_lifecycle as lifecycle
import parser_smoke_state as state
import parser_smoke_transport as phase_transport
import negative_http_transport as transport
from negative_http_transport import Denied


class HeldReplacementTests(unittest.TestCase):
    def setUp(self):
        import parser_held_replacement as replacement

        self.release = replacement
        self.before = {
            slug: dict(zip(replacement.previous.FIELDS, (identity, slug, version + 2, "ACTIVE", jwt, digest)))
            for slug, (identity, version, jwt, digest) in replacement.previous.START.items()
        }
        self.after = {**self.before, "ai-order-parse": {
            **self.before["ai-order-parse"], "version": 12, "ezbr_sha256": "e" * 64,
        }}

    def test_v16_replacement_binds_versions_bundle_and_jwt(self):
        live = {slug: {**row, "version": row["version"] + 4} for slug, row in self.after.items()}
        parser = "ai-order-parse"
        live[parser] = {**live[parser], "ezbr_sha256": self.release.V16_BUNDLE}
        self.assertEqual(len(self.release.v16_inventory(live, after=False)), 4)
        updated = {**live, parser: {**live[parser], "version": 17, "ezbr_sha256": "f" * 64}}
        self.assertEqual(len(self.release.v16_inventory(updated, after=True, bundle_sha="f" * 64)), 4)
        for drift in ({"verify_jwt": False}, {"version": 18}, {"ezbr_sha256": self.release.V16_BUNDLE}):
            with self.subTest(drift=drift), self.assertRaises(Denied):
                self.release.v16_inventory({**updated, parser: {**updated[parser], **drift}}, after=True)

    def test_only_exact_parser_replacement_is_accepted(self):
        self.assertEqual(len(self.release.replacement_inventory(self.before, after=False)), 4)
        self.assertEqual(len(self.release.replacement_inventory(self.after, after=True, bundle_sha="e" * 64)), 4)
        parser = self.after["ai-order-parse"]
        for drift in ({"version": 13}, {"verify_jwt": False}, {"id": "bad"},
                      {"version": 11}, {"ezbr_sha256": self.before["ai-order-parse"]["ezbr_sha256"]}):
            with self.subTest(drift=drift), self.assertRaises(Denied):
                self.release.replacement_inventory({**self.after, "ai-order-parse": {**parser, **drift}}, after=True)
        otp = self.after["msg91-otp"]
        with self.assertRaises(Denied):
            self.release.replacement_inventory({**self.after, "msg91-otp": {**otp, "version": 30}}, after=True)
        with self.assertRaises(Denied):
            self.release.replacement_inventory(self.after, after=True, bundle_sha="b" * 64)
        with self.assertRaises(Denied):
            self.release.replacement_inventory(self.after, after=False)

    def test_negative_gate_uses_exact_attestation_and_live_bundle(self):
        sha, run = "a" * 40, "98765"
        binding = self.release.deployment_binding(sha, run, {"functions": list(self.after.values())})
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, {
            "QA_REPLACEMENT_RUN": run, "RUNNER_TEMP": directory, "EXPECTED_SHA": sha,
            "QA_AUTHORIZATION": transport.DISPOSABLE_HELD_AUTHORIZATION,
        }, clear=True):
            folder = Path(directory) / "reviewed-replacement"
            folder.mkdir()
            evidence = folder / "qa-replacement.json"
            evidence.write_text(json.dumps(binding))
            self.assertEqual(self.release.reviewed_binding(), binding)
            self.assertTrue(transport.disposable_held_parser())
            with patch.object(transport, "function_inventory", return_value=self.after):
                transport.exact_function_set()
            with patch.object(transport, "function_inventory", return_value=self.before), self.assertRaises(Denied):
                transport.exact_function_set()
            for field, value in (("release_sha", "c" * 40), ("deployment_run_id", "234"),
                                 ("project_ref", "foreign"), ("bundle_sha256", "bad"),
                                 ("closure_sha256", "0" * 64)):
                with self.subTest(field=field), self.assertRaises(Denied):
                    evidence.write_text(json.dumps({**binding, field: value}))
                    self.release.reviewed_binding()
            evidence.write_text(json.dumps(binding))
            with patch.dict(os.environ, {"QA_AUTHORIZATION": transport.STANDARD_AUTHORIZATION}), self.assertRaises(Denied):
                self.release.reviewed_binding()

    def test_replacement_preserves_expired_diagnostic_history(self):
        from parser_followup_catalog import CATALOG

        previous = self.release.previous
        with patch.object(transport, "db") as mock_db, patch.object(previous, "history"), patch.object(
            previous, "catalog", return_value=previous.AFTER_CATALOG
        ):
            record = {"count": 1, "expired": True, "reserved": True, "sha": self.release.DIAGNOSTIC_ROW_SHA}
            mock_db.side_effect = [b"{}", json.dumps(record), b"catalog"]
            self.assertEqual(self.release.preservation({}), {
                "catalog_sha256": previous.AFTER_CATALOG,
                "diagnostic_history_sha256": self.release.DIAGNOSTIC_ROW_SHA,
            })
            self.assertEqual(mock_db.call_args_list[2].args, (CATALOG, {}))
            mock_db.side_effect = [b"{}", json.dumps({**record, "expired": False})]
            with self.assertRaisesRegex(Denied, "DIAGNOSTIC_HISTORY_DRIFT"):
                self.release.preservation({})

    def test_final_smoke_recovery_rejects_credential_rotation(self):
        import parser_final_smoke as final

        tag = final.replacement.previous.TAG
        approval = final.replacement.previous.PROVIDER_REFERENCE
        entries = [{"name": "GEMINI_API_KEY", "value": "a" * 64}]
        with patch.dict(os.environ, {"QA_APPROVED_CREDENTIAL_TAG": tag}), patch.object(
            transport, "management", return_value=entries
        ), patch.object(inv, "approved_credential", return_value=(approval, tag)), patch.object(
            final.replacement, "held_secrets"
        ) as held:
            self.assertEqual(lifecycle.verified_held_secrets(is_final=True), {"GEMINI_API_KEY": "a" * 64})
            held.assert_called_once_with(entries)
            held.side_effect = Denied("QA_REPLACEMENT_SECRET_DRIFT")
            with self.assertRaisesRegex(Denied, "QA_REPLACEMENT_SECRET_DRIFT"):
                lifecycle.verified_held_secrets(is_final=True)
        with patch.dict(os.environ, {"QA_APPROVED_CREDENTIAL_TAG": "b" * 64}), patch.object(
            transport, "management", return_value=entries
        ), patch.object(inv, "approved_credential", return_value=(approval, "b" * 64)):
            with self.assertRaisesRegex(Denied, "QA_FINAL_SMOKE_CREDENTIAL_DRIFT"):
                lifecycle.verified_held_secrets(is_final=True)

    def test_final_smoke_inventory_requires_exact_v12_and_coherent_recycles(self):
        import parser_final_smoke as final

        rows = {**self.after, "ai-order-parse": {**self.after["ai-order-parse"], "ezbr_sha256": final.BUNDLE}}
        for count in (0, 1, 2):
            recycled = {slug: {**row, "version": row["version"] + count} for slug, row in rows.items()}
            self.assertEqual(final.inventory(recycled, count), [recycled[slug] for slug in sorted(recycled)])
            with self.assertRaises(Denied):
                final.inventory(recycled, (count + 1) % 3)
        with self.assertRaises(Denied):
            final.inventory(self.after, 0)

    def test_negative_rebinds_only_fixed_v12_deployment_across_main(self):
        import parser_final_smoke as final

        run, current = final.DEPLOYMENT_RUN, "a" * 40
        binding = {"project_ref": transport.REF, "release_sha": final.DEPLOYMENT_SHA,
                   "deployment_run_id": run, "closure_sha256": self.release.CANDIDATE_CLOSURE,
                   "bundle_sha256": final.BUNDLE}
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, {
            "QA_REPLACEMENT_RUN": run, "RUNNER_TEMP": directory, "EXPECTED_SHA": current,
            "QA_AUTHORIZATION": transport.DISPOSABLE_HELD_AUTHORIZATION,
        }, clear=True):
            folder = Path(directory) / "reviewed-replacement"
            folder.mkdir()
            evidence = folder / "qa-replacement.json"
            evidence.write_text(json.dumps(binding))
            self.assertEqual(self.release.reviewed_binding(), binding)
            for drift in ({"bundle_sha256": "b" * 64}, {"release_sha": current}):
                evidence.write_text(json.dumps({**binding, **drift}))
                with self.assertRaises(Denied):
                    self.release.reviewed_binding()

    def test_replacement_requires_exact_independent_window_marker(self):
        now = dt.datetime(2026, 12, 7, 5, 0, tzinfo=dt.timezone.utc)
        env = {"RELEASE_SHA": "a" * 40, "PRIOR_RUN": "1234",
               "QA_WINDOW_APPROVER": "dineshmutrejabackup-cmd", "REPLACE_HELD": "true"}
        comment = {
            "issue_url": "https://api.github.com/repos/oasisbaklawa2006/oasis-supabase-core/issues/495",
            "user": {"login": env["QA_WINDOW_APPROVER"]},
            "created_at": "2026-12-07T04:59:00Z", "updated_at": "2026-12-07T04:59:00Z",
            "body": "\n".join(("QA-PARSER-EXCLUSIVE-WINDOW", "MAIN-MERGE-FREEZE",
                                "release_sha=" + env["RELEASE_SHA"], "preflight_run=1234",
                                "expires_at=2026-12-07T05:58:00Z")),
        }
        with self.assertRaisesRegex(Denied, "WINDOW_REPLACEMENT_APPROVAL_REQUIRED"):
            window.validate(comment, env, now, 900)
        comment["body"] += "\nQA-PARSER-V11-REPLACEMENT-APPROVED"
        self.assertEqual(window.validate(comment, env, now, 900), "2026-12-07T05:58:00Z")


class ParserReleaseTests(unittest.TestCase):
    def test_reviewed_kilogram_speech_aliases_preserve_exact_name_and_quantity(self):
        expected = [("synthetic genie cashew", 9, "kg")]
        for unit in ("kg", "kilogram", "kilograms", " KILOGRAMS "):
            smoke.verify_response(200, {"ok": True, "lines": [
                {"productName": "Synthetic Genie Cashew", "quantity": 9, "uom": unit}
            ]}, 200, expected, "order.wav")
        for name, quantity, unit in (("Synthetic Genie Cashew", 9000, "g"),
                                      ("Synthetic Genie Cashew", 8, "kg"),
                                      ("Synthetic Genie Cashew", 9, "g"),
                                      ("Synthetic Genie Cashew", 9, "kgs"),
                                      ("Synthetic Genie Cashew", 9, "kilogramme"),
                                      ("Synthetic Genie Almond", 9, "kg")):
            with contextlib.redirect_stdout(io.StringIO()), self.assertRaisesRegex(Denied, "UNEXPECTED_LINES:order.wav"):
                smoke.verify_response(200, {"ok": True, "lines": [
                    {"productName": name, "quantity": quantity, "uom": unit}
                ]}, 200, expected, "order.wav")

    def test_synthetic_mismatch_diagnostics_are_bounded_and_never_emit_content(self):
        expected = [("synthetic genie cashew", 9, "kg")]
        cases = [([{"productName": "PRIVATE-NAME", "quantity": 9, "uom": "kg"}], "product"),
                 ([{"productName": "synthetic genie cashew", "quantity": 17, "uom": "kg"}], "quantity"),
                 ([{"productName": "synthetic genie cashew", "quantity": 9, "uom": "PRIVATE-UNIT"}], "unit"),
                 ([], "product,quantity,unit,count")]
        for lines, fields in cases:
            output = io.StringIO()
            with contextlib.redirect_stdout(output), self.assertRaises(Denied):
                smoke.verify_response(200, {"ok": True, "lines": lines}, 200, expected, "order.wav")
            self.assertEqual(output.getvalue(), "QA_SYNTHETIC_LINES_MISMATCH:order.wav:" + fields +
                             ":actual_count=" + str(len(lines)) + ":expected_count=1\n")
            self.assertNotIn("PRIVATE", output.getvalue())
            self.assertNotIn("cashew", output.getvalue())
        output = io.StringIO()
        with contextlib.redirect_stdout(output), self.assertRaises(Denied):
            smoke.verify_expected_lines(cases[0][0], expected, "arbitrary-label")
        self.assertEqual(output.getvalue(), "")
        # Matching independent field multisets must not hide wrong associations.
        output = io.StringIO()
        with contextlib.redirect_stdout(output), self.assertRaises(Denied):
            smoke.verify_expected_lines([
                {"productName": "a", "quantity": 2, "uom": "kg"},
                {"productName": "b", "quantity": 1, "uom": "kg"}],
                [("a", 1, "kg"), ("b", 2, "kg")], "order.wav")
        self.assertIn(":association:", output.getvalue())

    def test_private_smoke_state_rejects_overwrite_and_unsafe_modes(self):
        with tempfile.TemporaryDirectory() as tmp:
            private = state.directory({"RUNNER_TEMP": tmp})
            state.create(private)
            self.assertEqual(private.stat().st_mode & 0o777, 0o700)
            record = {"run_id": "synthetic"}
            state.write(private, "intent.json", record)
            self.assertEqual(state.read(private, "intent.json"), record)
            self.assertEqual((private / "intent.json").stat().st_mode & 0o777, 0o600)
            with self.assertRaises(FileExistsError):
                state.write(private, "intent.json", record)
            with self.assertRaises(Denied):
                state.write(private, "../unapproved.json", record)
            (private / "intent.json").chmod(0o644)
            with self.assertRaises(Denied):
                state.read(private, "intent.json")
            state.remove(private)
            self.assertFalse(private.exists())

    def test_private_smoke_state_rejects_symlink(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            private = state.directory({"RUNNER_TEMP": tmp})
            state.create(private)
            outside = root / "outside.json"
            outside.write_text("{}")
            (private / "sessions.json").symlink_to(outside)
            with self.assertRaises(OSError):
                state.read(private, "sessions.json")
            state.remove(private)
            self.assertTrue(outside.exists())

    def test_separated_transport_rejects_privileged_env_and_wrong_release(self):
        sha = "a" * 40
        env = {"GITHUB_ACTIONS": "true", "GITHUB_EVENT_NAME": "workflow_dispatch",
               "GITHUB_REPOSITORY": phase_transport.REPO, "GITHUB_REF": "refs/heads/main",
               "GITHUB_WORKFLOW_REF": phase_transport.WORKFLOW, "EXPECTED_SHA": sha,
               "GITHUB_SHA": sha, "GITHUB_WORKFLOW_SHA": sha,
               "QA_AUTHORIZATION": phase_transport.AUTH, "GENIE_QA_SYNTHETIC_SMOKE_APPROVED": "true",
               "QA_SMOKE_RUN_ID": "00000000-0000-4000-8000-000000000001"}
        phase_transport.validate_context(env)
        for name in (*phase_transport.PRIVILEGED, "PGPASSWORD"):
            with self.assertRaisesRegex(Denied, "QA_SMOKE_PRIVILEGED_ENV_DENIED"):
                phase_transport.validate_context({**env, name: "synthetic"})
        with self.assertRaises(Denied):
            phase_transport.validate_context({**env, "GITHUB_SHA": "b" * 40})
        with self.assertRaises(Denied):
            phase_transport.validate_context({**env, "QA_AUTHORIZATION": lifecycle.RECOVERY})

    def test_smoke_session_handoff_exact_scope_and_calendar(self):
        run = "00000000-0000-4000-8000-000000000001"
        env = {"QA_SMOKE_RUN_ID": run, "EXPECTED_SHA": "a" * 40}
        sessions = [["00000000-0000-4000-8000-00000000000" + str(i), "header.payload.signature" + str(i)]
                    for i in (2, 3, 4)]
        record = {"run_id": run, "release_sha": env["EXPECTED_SHA"],
                  "expires_at": "2026-12-05T11:30:00Z", "sessions": sessions}
        with patch.object(state, "read", return_value=record):
            actual, expiry = phase_transport.session_data(Path("unused"), env)
            self.assertEqual(actual, sessions)
            self.assertEqual(expiry, dt.datetime(2026, 12, 5, 11, 30, tzinfo=dt.timezone.utc))
        for invalid in ({**record, "run_id": sessions[0][0]},
                        {**record, "release_sha": "b" * 40},
                        {**record, "expires_at": "2026-02-30T11:30:00Z"},
                        {**record, "sessions": [sessions[0]] * 3}):
            with patch.object(state, "read", return_value=invalid):
                with self.assertRaises(Denied):
                    phase_transport.session_data(Path("unused"), env)

    def test_cleanup_attempts_later_operations_after_individual_failure(self):
        uid = "00000000-0000-4000-8000-000000000002"
        run = "00000000-0000-4000-8000-000000000001"
        marker = {"id": uid}
        for failed in ("profile", "user", "profile_readback", "user_readback"):
            with self.subTest(failed=failed):
                responses = [(204, None), (204, None), (200, []), (200, [])]
                responses[("profile", "user", "profile_readback", "user_readback").index(failed)] = Denied("synthetic failure")
                with patch.object(lifecycle, "markers", side_effect=[[marker], [marker]]), patch.object(
                        lifecycle, "admin_request", side_effect=responses) as admin, patch.object(
                        lifecycle, "verified_logout", side_effect=Denied("synthetic logout failure")) as logout, patch.object(
                        transport, "scope") as scope, patch.object(transport, "snapshot", return_value=transport.BASELINE) as snapshot:
                    with self.assertRaisesRegex(Denied, "QA_SMOKE_CLEANUP_REQUIRED"):
                        lifecycle.cleanup({}, "synthetic", "synthetic", run, {uid: "synthetic-token"})
                    self.assertEqual([call.args[2] for call in admin.call_args_list],
                                     ["/rest/v1/profiles?id=eq." + uid,
                                      "/rest/v1/users?id=eq." + uid,
                                      "/rest/v1/profiles?id=eq." + uid + "&select=id",
                                      "/rest/v1/users?id=eq." + uid + "&select=id"])
                    logout.assert_called_once()
                    scope.assert_called_once()
                    snapshot.assert_called_once()

    def test_cleanup_removes_auth_only_after_empty_public_readbacks(self):
        uid = "00000000-0000-4000-8000-000000000002"
        run = "00000000-0000-4000-8000-000000000001"
        for body, should_delete in (([], True), ([{"id": uid}], False)):
            with self.subTest(should_delete=should_delete), patch.object(
                    lifecycle, "markers", side_effect=[[{"id": uid}], [] if should_delete else [{"id": uid}]]), patch.object(
                    lifecycle, "admin_request", side_effect=[(204, None), (204, None), (200, []), (200, body), (204, None)]) as admin, patch.object(
                    transport, "scope"), patch.object(transport, "snapshot", return_value=transport.BASELINE):
                if should_delete:
                    lifecycle.cleanup({}, "synthetic", "synthetic", run, {})
                    self.assertEqual(admin.call_args.args[2], "/auth/v1/admin/users/" + uid)
                else:
                    with self.assertRaises(Denied):
                        lifecycle.cleanup({}, "synthetic", "synthetic", run, {})
                    self.assertEqual(admin.call_count, 4)

    def test_session_window_reserves_finalize_time(self):
        expiry = "2026-12-05T11:30:00Z"
        boundary = lifecycle.utc(expiry) + dt.timedelta(seconds=lifecycle.FINALIZE_MARGIN)
        later = boundary + dt.timedelta(seconds=1)
        lifecycle.require_session_window([later] * 3, expiry)
        for invalid in ([later, later, boundary], [later, later], [later, later, boundary - dt.timedelta(seconds=1)]):
            with self.assertRaisesRegex(Denied, "QA_SMOKE_SESSION_WINDOW_TOO_SHORT"):
                lifecycle.require_session_window(invalid, expiry)
        with self.assertRaisesRegex(Denied, "QA_SMOKE_EXPIRY_INVALID"):
            lifecycle.utc("2026-02-30T11:30:00Z")


    def test_verified_logout_never_revokes_a_different_identity(self):
        uid = "00000000-0000-4000-8000-000000000002"
        with patch.object(transport, "http", return_value=(200, {"id": "foreign"})) as http:
            with self.assertRaisesRegex(Denied, "QA_SMOKE_LOGOUT_IDENTITY_MISMATCH"):
                lifecycle.verified_logout("synthetic", uid, "synthetic-token")
            http.assert_called_once()
        with patch.object(transport, "http", return_value=(401, {})) as http:
            self.assertEqual(lifecycle.verified_logout("synthetic", uid, "synthetic-token"), (204, None))
            http.assert_called_once()

    def test_finalizer_reconciles_failed_probe_and_destroys_local_state(self):
        run = "00000000-0000-4000-8000-000000000001"
        held = {"synthetic": "a" * 64}
        with tempfile.TemporaryDirectory() as tmp:
            env = {"RUNNER_TEMP": tmp, "EXPECTED_SHA": "b" * 40,
                   "QA_SMOKE_RUN_ID": run, "QA_SMOKE_PROBE_OUTCOME": "failure"}
            private = state.directory(env)
            state.create(private)
            state.write(private, "intent.json", {"run_id": run, "release_sha": env["EXPECTED_SHA"],
                        "held_sha256": lifecycle.inventory_digest(held)})
            values = lifecycle.binding(run, ["00000000-0000-4000-8000-000000000002",
                                             "00000000-0000-4000-8000-000000000003"],
                                       "2026-12-05T11:30:00Z")
            lifecycle.write_revocation_proof(private, run, env, values)
            with patch.object(lifecycle, "recover_values", side_effect=Denied("synthetic DB outage")) as db, patch.object(
                    lifecycle, "revoke_expected") as revoke, patch.object(lifecycle, "cleanup") as cleanup, patch.object(
                    lifecycle, "held_inventory", return_value=held), patch.object(transport, "assert_exact_main"):
                with self.assertRaisesRegex(Denied, "QA_SMOKE_PROBE_NOT_CERTIFIED"):
                    with patch.object(lifecycle, "service_key", return_value="synthetic"), patch.object(transport, "public_key", return_value="synthetic"):
                        lifecycle.finalize({}, run, env)
                revoke.assert_called_once_with(lifecycle.value_digests(values))
                db.assert_not_called()
                cleanup.assert_called_once_with({}, "synthetic", "synthetic", run, {})
                self.assertFalse(private.exists())

    def test_finalizer_revokes_even_if_service_credential_is_invalid(self):
        run = "00000000-0000-4000-8000-000000000001"
        with tempfile.TemporaryDirectory() as tmp:
            env = {"RUNNER_TEMP": tmp, "EXPECTED_SHA": "b" * 40,
                   "QA_SMOKE_RUN_ID": run, "QA_SMOKE_PROBE_OUTCOME": "failure"}
            private = state.directory(env)
            state.create(private)
            state.write(private, "intent.json", {"run_id": run, "release_sha": env["EXPECTED_SHA"],
                        "held_sha256": "a" * 64})
            values = lifecycle.binding(run, ["00000000-0000-4000-8000-000000000002",
                                             "00000000-0000-4000-8000-000000000003"],
                                       "2026-12-05T11:30:00Z")
            lifecycle.write_revocation_proof(private, run, env, values)
            with patch.object(lifecycle, "recover_values", side_effect=Denied("synthetic DB outage")) as db, patch.object(
                    lifecycle, "revoke_expected") as revoke, patch.object(lifecycle, "cleanup") as cleanup, patch.object(
                    lifecycle, "service_key", side_effect=Denied("QA_SMOKE_SERVICE_KEY_SCOPE")):
                with self.assertRaisesRegex(Denied, "QA_SMOKE_SERVICE_KEY_SCOPE"):
                    lifecycle.finalize({}, run, env)
                revoke.assert_called_once_with(lifecycle.value_digests(values))
                db.assert_not_called()
                cleanup.assert_not_called()
                self.assertFalse(private.exists())

    def test_seed_commits_only_after_setup_and_deadline_checks(self):
        run = "00000000-0000-4000-8000-000000000001"
        ids = ["00000000-0000-4000-8000-000000000002",
               "00000000-0000-4000-8000-000000000003"]
        expires = "2026-12-05T11:30:00Z"
        digests = {name: str(index) * 64 for index, name in enumerate(
            ("text_sha", "png_sha", "pdf_sha", "wav_sha", "xlsx_sha"), 1)}
        row = {"run_id": run, "reserved_mask": 0, "buyer_a": ids[0], "buyer_b": ids[1],
               "company_a": lifecycle.COMPANIES[0], "company_b": lifecycle.COMPANIES[1], **digests}
        for remaining, setup_fails in ((lifecycle.HANDOFF_MARGIN - 1, False),
                                       (lifecycle.HANDOFF_MARGIN + 1, True),
                                       (lifecycle.HANDOFF_MARGIN + 1, False)):
            with self.subTest(remaining=remaining, setup_fails=setup_fails):
                driver = MagicMock()
                conn = driver.connect.return_value
                cur = conn.cursor.return_value.__enter__.return_value
                cur.fetchone.side_effect = [("postgres", "off"), ({},), ([row],)]
                cur.rowcount = 1
                def finish_setup():
                    conn.commit.assert_not_called()
                    if setup_fails:
                        raise Denied("synthetic setup failure")
                current = lifecycle.utc(expires) - dt.timedelta(seconds=remaining)
                with patch.dict(sys.modules, {"psycopg2": driver}), patch.dict(os.environ, {}, clear=True), patch.object(
                        lifecycle, "validate_target"), patch.object(upgrade, "validate_after"), patch.object(
                        upgrade, "source_sql", return_value=(None, None, None)), patch.object(
                        transport, "assert_exact_main"), patch.object(lifecycle, "review"), patch.object(
                        lifecycle, "now", return_value=current):
                    if setup_fails or remaining < lifecycle.HANDOFF_MARGIN:
                        with self.assertRaises(Denied):
                            lifecycle.seed({"PGDATABASE": "synthetic", "PGSSLROOTCERT": "synthetic"},
                                           run, ids, digests, expires, finish_setup)
                        conn.commit.assert_not_called()
                    else:
                        lifecycle.seed({"PGDATABASE": "synthetic", "PGSSLROOTCERT": "synthetic"},
                                       run, ids, digests, expires, finish_setup)
                        conn.commit.assert_called_once()
                conn.rollback.assert_called_once()
                conn.close.assert_called_once()

    def test_seed_does_not_commit_when_clock_crosses_handoff_margin_in_successful_setup(self):
        run = "00000000-0000-4000-8000-000000000001"
        ids = ["00000000-0000-4000-8000-000000000002",
               "00000000-0000-4000-8000-000000000003"]
        expires = "2026-12-05T11:30:00Z"
        digests = {name: str(index) * 64 for index, name in enumerate(
            ("text_sha", "png_sha", "pdf_sha", "wav_sha", "xlsx_sha"), 1)}
        row = {"run_id": run, "reserved_mask": 0, "buyer_a": ids[0], "buyer_b": ids[1],
               "company_a": lifecycle.COMPANIES[0], "company_b": lifecycle.COMPANIES[1], **digests}
        driver = MagicMock()
        conn = driver.connect.return_value
        cur = conn.cursor.return_value.__enter__.return_value
        cur.fetchone.side_effect = [("postgres", "off"), ({},), ([row],)]
        cur.rowcount = 1
        clock = {"remaining": lifecycle.HANDOFF_MARGIN + 5}
        completed = []

        def finish_setup():
            # Setup succeeds, but the slow calls inside it consume the slack.
            conn.commit.assert_not_called()
            clock["remaining"] = lifecycle.HANDOFF_MARGIN - 1
            completed.append(True)

        def current():
            return lifecycle.utc(expires) - dt.timedelta(seconds=clock["remaining"])

        self.assertGreater(clock["remaining"], lifecycle.HANDOFF_MARGIN)
        with patch.dict(sys.modules, {"psycopg2": driver}), patch.dict(os.environ, {}, clear=True), patch.object(
                lifecycle, "validate_target"), patch.object(upgrade, "validate_after"), patch.object(
                upgrade, "source_sql", return_value=(None, None, None)), patch.object(
                transport, "assert_exact_main"), patch.object(lifecycle, "review"), patch.object(
                lifecycle, "now", side_effect=current):
            with self.assertRaisesRegex(Denied, "QA_SMOKE_WINDOW_TOO_SHORT_BEFORE_COMMIT"):
                lifecycle.seed({"PGDATABASE": "synthetic", "PGSSLROOTCERT": "synthetic"},
                               run, ids, digests, expires, finish_setup)
        self.assertEqual(completed, [True])
        conn.commit.assert_not_called()
        conn.rollback.assert_called_once()
        conn.close.assert_called_once()

    def test_handoff_budget_is_derived_from_the_transport_gate(self):
        self.assertEqual(lifecycle.HANDOFF_MARGIN,
                         phase_transport.PROBE_MIN_SECONDS + phase_transport.DEADLINE_RESERVE
                         + lifecycle.HANDOFF_DELAY_BUDGET)
        self.assertEqual(lifecycle.PRESEED_MARGIN, lifecycle.HANDOFF_MARGIN + lifecycle.SETUP_BUDGET)
        self.assertGreater(lifecycle.HANDOFF_DELAY_BUDGET, 0)
        # A window opened at the handoff margin is still inside the transport gate.
        self.assertLessEqual(lifecycle.PRESEED_MARGIN, phase_transport.PROBE_MAX_WINDOW)

    def test_revocation_proof_is_exported_before_activation_without_secret_values(self):
        run = "00000000-0000-4000-8000-000000000001"
        ids = ["00000000-0000-4000-8000-000000000002",
               "00000000-0000-4000-8000-000000000003"]
        env = {"EXPECTED_SHA": "b" * 40}
        values = lifecycle.binding(run, ids, "2026-12-05T11:30:00Z")
        with tempfile.TemporaryDirectory() as tmp:
            private = state.directory({"RUNNER_TEMP": tmp})
            state.create(private)
            lifecycle.write_revocation_proof(private, run, env, values)
            exported = Path(tmp) / state.EXPORT
            self.assertTrue(exported.is_file())
            self.assertEqual(exported.stat().st_mode & 0o777, 0o600)
            record = json.loads(exported.read_text())
            self.assertEqual(record, {"run_id": run, "release_sha": "b" * 40,
                                      "digests": lifecycle.value_digests(values)})
            # The run UUID is a public record field; the access content is not.
            self.assertNotIn(values[lifecycle.NAMES[0]], exported.read_text())
            for uid in ids:
                self.assertNotIn(uid, exported.read_text())
            self.assertEqual(state.read_record(exported), record)
            with self.assertRaises(Denied):
                state.read_record(Path(tmp) / "elsewhere.json")

    def test_finalizer_preserves_revocation_proof_when_revocation_fails(self):
        run = "00000000-0000-4000-8000-000000000001"
        held = {"synthetic": "a" * 64}
        with tempfile.TemporaryDirectory() as tmp:
            env = {"RUNNER_TEMP": tmp, "EXPECTED_SHA": "b" * 40,
                   "QA_SMOKE_RUN_ID": run, "QA_SMOKE_PROBE_OUTCOME": "failure"}
            private = state.directory(env)
            state.create(private)
            state.write(private, "intent.json", {"run_id": run, "release_sha": env["EXPECTED_SHA"],
                        "held_sha256": lifecycle.inventory_digest(held)})
            values = lifecycle.binding(run, ["00000000-0000-4000-8000-000000000002",
                                             "00000000-0000-4000-8000-000000000003"],
                                       "2026-12-05T11:30:00Z")
            lifecycle.write_revocation_proof(private, run, env, values)
            with patch.object(lifecycle, "revoke_expected", side_effect=Denied("QA_SMOKE_SECRET_MUTATION_FAILED")), patch.object(
                    lifecycle, "cleanup") as cleanup, patch.object(
                    lifecycle, "service_key", return_value="synthetic"), patch.object(
                    transport, "public_key", return_value="synthetic"):
                with self.assertRaisesRegex(Denied, "QA_SMOKE_SECRET_MUTATION_FAILED"):
                    lifecycle.finalize({}, run, env)
                cleanup.assert_called_once()
            self.assertEqual(sorted(path.name for path in private.iterdir()), ["revocation.json"])
            self.assertEqual(lifecycle.local_revocation_proof(private, run, env),
                             lifecycle.value_digests(values))
            self.assertTrue((Path(tmp) / state.EXPORT).is_file())

    def test_recovery_reads_exact_record_without_a_ledger_row(self):
        run = "00000000-0000-4000-8000-000000000001"
        ids = ["00000000-0000-4000-8000-000000000002",
               "00000000-0000-4000-8000-000000000003"]
        values = lifecycle.binding(run, ids, "2026-12-05T11:30:00Z")
        digests = lifecycle.value_digests(values)
        with tempfile.TemporaryDirectory() as tmp:
            record = Path(tmp) / state.EXPORT
            record.write_text(json.dumps({"run_id": run, "release_sha": "a" * 40, "digests": digests}))
            env = {"QA_SMOKE_REVOCATION_RECORD": str(record),
                   "QA_SMOKE_REVOCATION_RELEASE_SHA": "a" * 40,
                   "EXPECTED_SHA": "b" * 40}
            # No committed ledger row: the record alone supplies the proof.
            with patch.object(lifecycle, "ledger", return_value=[]):
                self.assertEqual(lifecycle.recovery_expected({}, env, run), digests)
            # The original workflow SHA is required, even when cleanup uses newer main.
            for source_sha in ("", env["EXPECTED_SHA"]):
                with self.subTest(source_sha=source_sha), patch.object(lifecycle, "ledger") as read:
                    with self.assertRaisesRegex(Denied, "QA_SMOKE_REVOCATION_PROOF_INVALID"):
                        lifecycle.recovery_expected(
                            {}, {**env, "QA_SMOKE_REVOCATION_RELEASE_SHA": source_sha}, run)
                    read.assert_not_called()
            # A failing ledger read does not block revocation of the exact record.
            with patch.object(lifecycle, "ledger", side_effect=Denied("synthetic DB outage")):
                self.assertEqual(lifecycle.recovery_expected({}, env, run), digests)
            # A ledger row that disagrees with the record is refused.
            row = {"run_id": run, "buyer_a": ids[1], "buyer_b": ids[0],
                   "expires_at": "2026-12-05T11:30:00+00:00", "reserved_mask": 0}
            with patch.object(lifecycle, "ledger", return_value=[row]):
                with self.assertRaisesRegex(Denied, "QA_SMOKE_REVOCATION_PROOF_MISMATCH"):
                    lifecycle.recovery_expected({}, env, run)
            # A record for another run, or a malformed one, is refused.
            with self.assertRaisesRegex(Denied, "QA_SMOKE_REVOCATION_PROOF_INVALID"):
                lifecycle.recovery_expected({}, env, ids[0])
            record.write_text(json.dumps({"run_id": run, "release_sha": "a" * 40,
                                          "digests": {**digests, lifecycle.NAMES[0]: "z" * 64}}))
            with self.assertRaisesRegex(Denied, "QA_SMOKE_REVOCATION_PROOF_INVALID"):
                lifecycle.recovery_expected({}, env, run)
            # Without a record or ledger row the proof is empty: existing access is foreign.
            with patch.object(lifecycle, "ledger", return_value=[]):
                self.assertEqual(lifecycle.recovery_expected({}, {}, run), {})
            with patch.object(lifecycle, "ledger", side_effect=Denied("synthetic DB outage")):
                with self.assertRaisesRegex(Denied, "synthetic DB outage"):
                    lifecycle.recovery_expected({}, {}, run)
        # Revocation still refuses a current digest that differs from the record.
        with patch.object(lifecycle, "secrets_map", return_value={lifecycle.NAMES[0]: "f" * 64}), patch.object(
                lifecycle, "mutate_secrets") as change:
            with self.assertRaisesRegex(Denied, "QA_SMOKE_FOREIGN_ACCESS"):
                lifecycle.revoke_expected(digests)
            change.assert_not_called()

    def test_revocation_proof_rejects_foreign_run_or_release(self):
        run = "00000000-0000-4000-8000-000000000001"
        ids = ["00000000-0000-4000-8000-000000000002",
               "00000000-0000-4000-8000-000000000003"]
        env = {"EXPECTED_SHA": "b" * 40}
        values = lifecycle.binding(run, ids, "2026-12-05T11:30:00Z")
        with tempfile.TemporaryDirectory() as tmp:
            private = state.directory({"RUNNER_TEMP": tmp})
            state.create(private)
            lifecycle.write_revocation_proof(private, run, env, values)
            expected = lifecycle.local_revocation_proof(private, run, env)
            self.assertEqual(expected, lifecycle.value_digests(values))
            for foreign_run, foreign_env in ((ids[0], env), (run, {"EXPECTED_SHA": "c" * 40})):
                with self.assertRaises(Denied):
                    lifecycle.local_revocation_proof(private, foreign_run, foreign_env)
            with patch.object(lifecycle, "secrets_map", side_effect=[expected, {}]), patch.object(
                    lifecycle, "mutate_secrets") as change:
                lifecycle.revoke_expected(expected)
                change.assert_called_once_with("DELETE", list(lifecycle.NAMES))

    def test_v17_recovery_runs_without_paid_smoke_evidence(self):
        from parser_final_smoke import V17_RUN

        sha = "a" * 40
        env = {
            "GITHUB_ACTIONS": "true", "GITHUB_EVENT_NAME": "workflow_dispatch",
            "GITHUB_REPOSITORY": "oasisbaklawa2006/oasis-supabase-core",
            "GITHUB_REF": "refs/heads/main", "GITHUB_WORKFLOW_REF": lifecycle.WORKFLOW,
            "GITHUB_WORKFLOW_SHA": sha, "EXPECTED_SHA": sha, "GITHUB_SHA": sha,
            "GITHUB_RUN_ATTEMPT": "1", "QA_AUTHORIZATION": lifecycle.RECOVERY,
            "QA_SMOKE_RUN_ID": V17_RUN, "QA_SMOKE_PHASE": "prepare",
            "QA_WINDOW_APPROVER": "dineshmutrejabackup-cmd",
        }
        comment = {
            "user": {"login": "dineshmutrejabackup-cmd"},
            "created_at": "2026-12-07T08:00:00Z", "updated_at": "2026-12-07T08:00:00Z",
            "body": "\n".join(("QA-PARSER-EXCLUSIVE-WINDOW", "MAIN-MERGE-FREEZE",
                              "QA-GENIE-SMOKE-CLEANUP-APPROVED", "release_sha="+sha,
                              "run_id="+V17_RUN, "expires_at=2026-12-07T08:59:00Z")),
        }
        current = dt.datetime(2026, 12, 7, 8, 10, tzinfo=dt.timezone.utc)
        with contextlib.ExitStack() as mocks:
            mocks.enter_context(patch.dict(os.environ, env, clear=True))
            mocks.enter_context(patch.object(lifecycle, "validate_target"))
            mocks.enter_context(patch.object(transport, "assert_exact_main"))
            mocks.enter_context(patch.object(upgrade, "read_github_comment", return_value=comment))
            mocks.enter_context(patch.object(lifecycle, "now", return_value=current))
            mocks.enter_context(patch.object(lifecycle, "ledger", return_value=[]))
            mocks.enter_context(patch.object(lifecycle, "recovery_expected", return_value={}))
            revoke = mocks.enter_context(patch.object(lifecycle, "revoke_expected"))
            cleanup = mocks.enter_context(patch.object(lifecycle, "cleanup"))
            mocks.enter_context(patch.object(lifecycle, "service_key"))
            mocks.enter_context(patch.object(transport, "public_key"))
            mocks.enter_context(patch.object(lifecycle, "secrets_map", return_value={}))
            mocks.enter_context(patch.object(lifecycle.final_smoke, "close"))
            mocks.enter_context(patch.object(lifecycle, "verified_held_secrets"))
            mocks.enter_context(patch.object(transport, "snapshot", return_value=transport.BASELINE))
            inventory = mocks.enter_context(patch.object(lifecycle.final_smoke, "closed_inventory"))
            lifecycle.execute({})
            revoke.assert_called_once_with({})
            cleanup.assert_called_once()
            inventory.assert_not_called()

    def test_smoke_lifecycle_exact_binding_and_recovery(self):
        run = "00000000-0000-4000-8000-000000000001"
        ids = ["00000000-0000-4000-8000-000000000002",
               "00000000-0000-4000-8000-000000000003"]
        expiry = "2026-12-05T11:30:00Z"
        values = lifecycle.binding(run, ids, expiry)
        self.assertEqual(json.loads(values[lifecycle.NAMES[0]]),
                         {"users": ids, "expires_at": expiry})
        self.assertEqual(values[lifecycle.NAMES[1]], run)
        row = {"run_id": run, "buyer_a": ids[0], "buyer_b": ids[1],
               "expires_at": "2026-12-05T11:30:00+00:00", "reserved_mask": 63}
        with patch.object(lifecycle, "ledger", return_value=[row]):
            self.assertEqual(lifecycle.recover_values({}, run), values)
            with self.assertRaisesRegex(Denied, "QA_SMOKE_FOREIGN_LEDGER"):
                lifecycle.recover_values({}, ids[0])
        with patch.object(lifecycle, "secrets_map", side_effect=[
                lifecycle.value_digests(values), {}]), patch.object(
                lifecycle, "mutate_secrets") as change:
            lifecycle.revoke(values)
            change.assert_called_once_with("DELETE", list(lifecycle.NAMES))
        with patch.object(lifecycle, "secrets_map", return_value={
                lifecycle.NAMES[0]: "f" * 64}), patch.object(
                lifecycle, "mutate_secrets") as change:
            with self.assertRaisesRegex(Denied, "QA_SMOKE_FOREIGN_ACCESS"):
                lifecycle.revoke(values)
            change.assert_not_called()

    def test_smoke_lifecycle_markers_reject_foreign_and_duplicate_identities(self):
        run = "00000000-0000-4000-8000-000000000001"
        uid = "00000000-0000-4000-8000-000000000002"
        row = {"id": uid, "run": run, "slot": "a",
               "email": lifecycle.email_for(run, "a")}
        with patch.object(transport, "db", return_value=json.dumps([row]).encode()):
            self.assertEqual(lifecycle.markers({}, run), [row])
        for bad in ([row, row], [{**row, "run": uid}],
                    [{**row, "email": "original-buyer@example.invalid"}],
                    [{**row, "slot": "unexpected"}]):
            with patch.object(transport, "db", return_value=json.dumps(bad).encode()):
                with self.assertRaises(Denied):
                    lifecycle.markers({}, run)

    def test_smoke_lifecycle_independent_attestation_exact_bindings(self):
        current = dt.datetime(2026, 12, 5, 10, 0, tzinfo=dt.timezone.utc)
        env = {"QA_SMOKE_REVIEW_COMMENT": "123", "QA_WINDOW_APPROVER": "dineshmutrejabackup-cmd",
               "QA_AUTHORIZATION": lifecycle.AUTH, "EXPECTED_SHA": "a" * 40,
               "QA_SMOKE_RUN_ID": "00000000-0000-4000-8000-000000000001",
               "QA_NEGATIVE_RUN": "456", "QA_FIXTURE_RUN": "789", "QA_FIXTURE_ARTIFACT": "101",
               "QA_APPROVED_MANIFEST_SHA256": "b" * 64}
        body = "\n".join(["QA-PARSER-EXCLUSIVE-WINDOW", "MAIN-MERGE-FREEZE",
                          "QA-GENIE-SIX-SLOT-SMOKE-APPROVED", "release_sha=" + env["EXPECTED_SHA"],
                          "run_id=" + env["QA_SMOKE_RUN_ID"], "negative_run=456",
                          "fixture_run=789", "fixture_artifact=101",
                          "manifest_sha256=" + env["QA_APPROVED_MANIFEST_SHA256"],
                          "provider_cap_inr=100", "gemini_only=true", "synthetic_only=true",
                          "provider_retention_reviewed=true", "expires_at=2026-12-05T10:45:00Z"])
        comment = {"user": {"login": "dineshmutrejabackup-cmd"},
                   "created_at": "2026-12-05T09:59:00Z",
                   "updated_at": "2026-12-05T09:59:00Z", "body": body}
        with patch.object(lifecycle, "now", return_value=current), patch.object(
                upgrade, "read_github_comment", return_value=comment):
            self.assertEqual(lifecycle.review(env, 1800),
                             current + dt.timedelta(minutes=45))
            for alteration in ("provider_cap_inr=1000", "gemini_only=false",
                               "negative_run=457", "fixture_artifact=102"):
                key = alteration.split("=")[0]
                old = comment["body"]
                comment["body"] = "\n".join(alteration if line.startswith(key+"=") else line
                                              for line in body.splitlines())
                with self.assertRaises(Denied):
                    lifecycle.review(env, 1800)
                comment["body"] = old
            comment["body"] = body + "\nnegative_run=999"
            with self.assertRaises(Denied):
                lifecycle.review(env, 1800)

    def test_explicit_probe_interface_runs_only_six_positive_slots(self):
        key = "sb_publishable_synthetic"
        tokens = ("synthetic-a", "synthetic-b", "synthetic-denied")
        fixtures = [(name, {"mode": mode, "file_name": name},
                     smoke.EXPECTED_XLSX if mime == smoke.MIME_XLSX else smoke.EXPECTED)
                    for name, mode, mime in smoke.MEDIA]
        with patch.object(smoke, "verified_media", return_value=fixtures), patch.object(
                smoke, "verify_identities") as identities, patch.object(
                smoke, "negative_probes") as negatives, patch.object(smoke, "probe") as probe:
            smoke.run_probes(key, tokens, Path("synthetic-fixtures"),
                             "a" * 64, approved=True)
            identities.assert_called_once_with(key, tokens)
            negatives.assert_called_once_with(key, tokens[0], tokens[2])
            calls = [entry.args for entry in probe.call_args_list]
            self.assertEqual([args[1] for args in calls],
                             ["cross_buyer_media", "text_a", "text_b",
                              *[name for name, _, _ in fixtures],
                              "replay_text_a", "replay_text_b"])
            self.assertEqual([args[4] for args in calls],
                             [429, 200, 200, 200, 200, 200, 200, 429, 429])
            self.assertEqual([args[2] for args in calls if args[4] == 200],
                             [tokens[0], tokens[1], *([tokens[0]] * 4)])

    def test_five_slot_probes_keep_strict_checks_and_skip_wav(self):
        key = "sb_publishable_synthetic"
        tokens = ("synthetic-a", "synthetic-b", "synthetic-denied")
        fixtures = [(name, {"mode": mode, "file_name": name},
                     smoke.EXPECTED_XLSX if mime == smoke.MIME_XLSX else smoke.EXPECTED)
                    for name, mode, mime in smoke.MEDIA]
        with patch.object(smoke, "verified_media", return_value=fixtures), patch.object(
                smoke, "verify_identities"), patch.object(
                smoke, "negative_probes") as negatives, patch.object(smoke, "probe") as probe:
            smoke.run_probes(key, tokens, Path("synthetic-fixtures"), "a" * 64,
                             approved=True, include_wav=False)
        negatives.assert_called_once_with(key, tokens[0], tokens[2])
        calls = [entry.args for entry in probe.call_args_list]
        self.assertEqual([args[1] for args in calls],
                         ["cross_buyer_media", "text_a", "text_b", "order.png", "order.pdf",
                          "xlsxwriter_formulas.xlsx", "replay_text_a", "replay_text_b"])
        self.assertEqual([args[5] for args in calls if args[4] == 200],
                         [smoke.EXPECTED] * 4 + [smoke.EXPECTED_XLSX])

    def test_explicit_probe_interface_stops_before_positive_on_failed_negative(self):
        key = "sb_publishable_synthetic"
        tokens = ("synthetic-a", "synthetic-b", "synthetic-denied")
        with patch.object(smoke, "verified_media", return_value=[]), patch.object(
                smoke, "verify_identities"), patch.object(
                smoke, "negative_probes", side_effect=Denied("synthetic denial failed")), patch.object(
                smoke, "probe") as probe:
            with self.assertRaises(Denied):
                smoke.run_probes(key, tokens, Path("synthetic-fixtures"),
                                 "a" * 64, approved=True)
            probe.assert_not_called()
        with patch.object(smoke, "verified_media") as fixtures, patch.object(
                smoke, "verify_identities") as identities, patch.object(smoke, "probe") as probe:
            with self.assertRaisesRegex(Denied, "PROVIDER_SMOKE_NOT_APPROVED"):
                smoke.run_probes(key, tokens, Path("synthetic-fixtures"),
                                 "a" * 64, approved=False)
            fixtures.assert_not_called()
            identities.assert_not_called()
            probe.assert_not_called()

    def test_smoke_lifecycle_exact_ledger_denials(self):
        smoke.verify_response(429, {"ok": False, "error": "QA request not authorized"},
                              429, None, "replay_text_a")
        for body in ({"ok": False, "error": "provider quota"},
                     {"ok": False, "error": "QA request not authorized", "lines": []}):
            with self.assertRaises(Denied):
                smoke.verify_response(429, body, 429, None, "replay_text_a")

    def test_secret_inventory_fail_closed(self):
        inv.validate_secret_names([{"name": "GEMINI_API_KEY"}])
        for rows in ([], [{"name": "GEMINI_API_KEY"}, {"name": "OPENAI_API_KEY"}],
                     [{"name": "GEMINI_API_KEY"}, {"name": "GEMINI_API_KEY"}]):
            with self.assertRaises(Denied):
                inv.validate_secret_names(rows)

    def test_exact_functions_and_first_deploy(self):
        rows = {slug: {"slug": slug, "version": version, "ezbr_sha256": digest,
                       "status": "ACTIVE", "verify_jwt": False}
                for slug, (version, digest) in inv.BUNDLES.items()}
        reference = "Core#495:QA-PARSER-APPROVED:123"
        digest = "b" * 64
        env = {"QA_GEMINI_APPROVAL_REFERENCE": reference, "APPROVAL_REFERENCE": reference,
               "QA_GEMINI_APPROVED_DIGEST": digest, "QA_CREDENTIAL_TAG_KEY": "c" * 64}
        with patch.dict(os.environ, env), patch.object(inv, "management", return_value=[{"name": "GEMINI_API_KEY", "value": digest}]), patch.object(inv, "function_inventory", return_value=rows):
            evidence = inv.snapshot("before")
            self.assertEqual(len(evidence["functions"]), 3)
            self.assertEqual(set(evidence), {"project_ref", "credential_approval", "credential_tag", "functions"})
            self.assertEqual(evidence["credential_approval"], reference)
            self.assertNotIn(digest, str(evidence))
            rows["ai-order-parse"] = {"id": "12345678-1234-1234-1234-123456789abc",
                                      "slug": "ai-order-parse", "version": 1,
                                      "status": "ACTIVE", "verify_jwt": True,
                                      "ezbr_sha256": "a" * 64}
            self.assertEqual(len(inv.snapshot("after")["functions"]), 4)
            with self.assertRaises(Denied):
                inv.snapshot("before")
            rows["ai-order-parse"]["verify_jwt"] = False
            with self.assertRaises(Denied):
                inv.snapshot("after")

    def test_credential_binding_rejects_rotation(self):
        reference = "Core#495:QA-PARSER-APPROVED:123"
        env = {"QA_GEMINI_APPROVAL_REFERENCE": reference, "APPROVAL_REFERENCE": reference,
               "QA_GEMINI_APPROVED_DIGEST": "a" * 64, "QA_CREDENTIAL_TAG_KEY": "c" * 64}
        with patch.dict(os.environ, env):
            with self.assertRaises(Denied):
                inv.approved_credential([{"name": "GEMINI_API_KEY", "value": "b" * 64}])

    def test_credential_tag_changes_even_with_same_approval(self):
        reference = "Core#495:QA-PARSER-APPROVED:123"
        env = {"QA_GEMINI_APPROVAL_REFERENCE": reference, "APPROVAL_REFERENCE": reference,
               "QA_CREDENTIAL_TAG_KEY": "c" * 64}
        tags = []
        for digest in ("a" * 64, "b" * 64):
            with patch.dict(os.environ, dict(env, QA_GEMINI_APPROVED_DIGEST=digest)):
                approval, tag = inv.approved_credential([{"name": "GEMINI_API_KEY", "value": digest}])
                self.assertEqual(approval, reference)
                self.assertNotEqual(tag, digest)
                tags.append(tag)
        self.assertNotEqual(*tags)

    def test_writer_window_rejects_expiry_and_insufficient_budget(self):
        now = dt.datetime(2026, 1, 1, 12, 0, tzinfo=dt.timezone.utc)
        env = {"QA_WINDOW_APPROVER": "reviewer", "RELEASE_SHA": "a" * 40, "PRIOR_RUN": "123"}
        comment = {"issue_url": "https://api.github.com/repos/oasisbaklawa2006/oasis-supabase-core/issues/495",
                   "user": {"login": "reviewer"}, "created_at": "2026-01-01T11:55:00Z",
                   "updated_at": "2026-01-01T11:55:00Z",
                   "body": "QA-PARSER-EXCLUSIVE-WINDOW\nMAIN-MERGE-FREEZE\nrelease_sha=" + "a" * 40 +
                           "\npreflight_run=123\nexpires_at=2026-01-01T12:20:00Z"}
        self.assertEqual(window.validate(comment, env, now, 900), "2026-01-01T12:20:00Z")
        for duplicate in ("release_sha=" + "b" * 40, "preflight_run=456"):
            with self.assertRaises(Denied):
                window.validate(dict(comment, body=comment["body"] + "\n" + duplicate), env, now)
        for minutes in (6, 20):
            with self.assertRaises(Denied):
                window.validate(comment, env, now + dt.timedelta(minutes=minutes), 900)

    def test_pinned_rpc_definition_and_grants(self):
        rows = {name: {"definition_sha256": digest, "owner": "postgres",
                       "acl": preservation.REVIEWED_ACL, "anon": False,
                       "authenticated": True, "service_role": True}
                for name, digest in ((preservation.ELIGIBLE_RPC, preservation.ELIGIBLE_HASH),
                                     (preservation.CAS_RPC, preservation.CAS_HASH))}
        preservation.validate_rpc_fingerprints(rows)
        for field, value in (("anon", True), ("owner", "other"), ("acl", "{}"),
                             ("definition_sha256", "f" * 64), ("authenticated", False)):
            changed = dict(rows, **{preservation.ELIGIBLE_RPC: dict(rows[preservation.ELIGIBLE_RPC], **{field: value})})
            with self.assertRaises(Denied):
                preservation.validate_rpc_fingerprints(changed)

    def test_exact_parser_pin(self):
        identity = "12345678-1234-1234-1234-123456789abc"
        digest = "a" * 64
        rows = {slug: {} for slug in transport.BUNDLES}
        parser = {"id": identity, "version": 1, "ezbr_sha256": digest,
                  "verify_jwt": True, "status": "ACTIVE"}
        with patch.object(transport, "function_inventory", return_value=rows):
            with patch.dict(os.environ, {"QA_APPROVED_PARSER_BUNDLE": ""}):
                transport.exact_function_set()
                rows["ai-order-parse"] = dict(parser)
                with self.assertRaises(Denied):
                    transport.exact_function_set()
            with patch.dict(os.environ, {"QA_APPROVED_PARSER_BUNDLE": identity + ":1:" + digest}):
                transport.exact_function_set()
                for key, value in (("id", "wrong"), ("version", 2), ("version", True),
                                   ("ezbr_sha256", "b" * 64), ("verify_jwt", False),
                                   ("status", "INACTIVE")):
                    rows["ai-order-parse"] = dict(parser, **{key: value})
                    with self.assertRaises(Denied):
                        transport.exact_function_set()

    def test_budget_v2_requires_explicit_version_pin(self):
        identity = "12345678-1234-1234-1234-123456789abc"
        digest = "a" * 64
        rows = {slug: {} for slug in transport.BUNDLES}
        rows["ai-order-parse"] = {"id": identity, "version": 2, "ezbr_sha256": digest,
                                 "verify_jwt": True, "status": "ACTIVE"}
        with patch.object(transport, "function_inventory", return_value=rows):
            with patch.dict(os.environ, {"QA_APPROVED_PARSER_BUNDLE": identity + ":2:" + digest}):
                transport.exact_function_set()
            for bad in (identity + ":1:" + digest, identity + ":3:" + digest):
                with patch.dict(os.environ, {"QA_APPROVED_PARSER_BUNDLE": bad}):
                    with self.assertRaises(Denied):
                        transport.exact_function_set()

    def test_budget_upgrade_held_inventory_and_exact_old_identity(self):
        rows = {slug: {"slug": slug, "version": version, "ezbr_sha256": digest,
                       "status": "ACTIVE", "verify_jwt": False}
                for slug, (version, digest) in transport.BUNDLES.items()}
        identity, _, digest = upgrade.V1_PIN.split(":")
        rows["ai-order-parse"] = {"id": identity, "slug": "ai-order-parse", "version": 1,
                                  "ezbr_sha256": digest, "status": "ACTIVE", "verify_jwt": True}
        entries = [{"name": "GEMINI_API_KEY"}]
        env = {"QA_APPROVED_PARSER_BUNDLE": upgrade.V1_PIN, "QA_APPROVED_CREDENTIAL_TAG": "a" * 64}
        with patch.object(inv, "approved_credential", return_value=("reviewed", "a" * 64)):
            upgrade.validate_inventory(rows, entries, 1, env)
            for extra in ("GENIE_QA_PARSER_ACCESS", "GENIE_QA_SMOKE_RUN_ID"):
                with self.assertRaises(Denied):
                    upgrade.validate_inventory(rows, entries + [{"name": extra}], 1, env)
            with self.assertRaises(Denied):
                upgrade.validate_inventory(rows, entries, 2, env)
            rows["ai-order-parse"] = dict(rows["ai-order-parse"], version=2, ezbr_sha256="b" * 64)
            upgrade.validate_inventory(rows, entries, 2, env)
            with self.assertRaises(Denied):
                upgrade.validate_inventory(rows, entries, 2, dict(env, QA_APPROVED_PARSER_BUNDLE="wrong"))

    def test_budget_job_clock_and_live_writer_attestation(self):
        now = dt.datetime(2026, 12, 5, 4, 0, tzinfo=dt.timezone.utc)
        with tempfile.TemporaryDirectory() as tmp:
            start = Path(tmp) / "start"
            start.write_text(str(int(now.timestamp()) - 600))
            deadline = Path(tmp) / "deadline"
            deadline.write_text("2026-12-05T04:30:00Z\n")
            env = {"QA_JOB_START_FILE": str(start), "QA_WINDOW_DEADLINE_FILE": str(deadline),
                   "QA_AUTHORIZATION": upgrade.AUTHORIZATION, "WINDOW_REFERENCE": "123",
                   "QA_WINDOW_APPROVER": "reviewer", "RELEASE_SHA": "a"*40, "PRIOR_RUN": "456",
                   "GH_TOKEN": "test_token"}
            upgrade.verify_job_clock(env, now, 1200)
            with self.assertRaisesRegex(Denied, "QA_JOB_TIME_INSUFFICIENT"):
                upgrade.verify_job_clock(env, now + dt.timedelta(seconds=1), 1200)
            with self.assertRaises(Denied):
                upgrade.verify_job_clock(env, now - dt.timedelta(seconds=601), 1200)
            comment = {"id": 123, "issue_url": "https://api.github.com/repos/oasisbaklawa2006/oasis-supabase-core/issues/495",
                       "user": {"login": "reviewer"}, "created_at": "2026-12-05T03:59:00Z",
                       "updated_at": "2026-12-05T03:59:00Z",
                       "body": "QA-PARSER-EXCLUSIVE-WINDOW\nMAIN-MERGE-FREEZE\nrelease_sha="+"a"*40+"\npreflight_run=456\nexpires_at=2026-12-05T04:30:00Z"}
            real_datetime = dt.datetime
            with patch.object(upgrade.dt, "datetime", wraps=real_datetime) as clock, patch.object(
                    upgrade.http.client, "HTTPSConnection") as connect:
                clock.now.return_value = now
                clock.fromisoformat.side_effect = real_datetime.fromisoformat
                connection = connect.return_value
                response = connection.getresponse.return_value
                response.status = 200
                response.read.return_value = json.dumps(comment).encode()
                upgrade.verify_live_writer(env, 900)
                connect.assert_called_once_with("api.github.com", timeout=30)
                connection.request.assert_called_once_with(
                    "GET", "/repos/oasisbaklawa2006/oasis-supabase-core/issues/comments/123",
                    headers={"Authorization": "Bearer test_token",
                             "Accept": "application/vnd.github+json",
                             "User-Agent": "oasis-genie-qa-budget-upgrade",
                             "X-GitHub-Api-Version": "2022-11-28"},
                )
                response.read.assert_called_once_with(1_048_577)
                connection.close.assert_called_once_with()
                comment["updated_at"] = "2026-12-05T04:00:00Z"
                response.read.return_value = json.dumps(comment).encode()
                with self.assertRaisesRegex(Denied, "WINDOW_EDITED"):
                    upgrade.verify_live_writer(env, 900)
                comment["updated_at"] = comment["created_at"]
                comment["body"] = comment["body"].replace("04:30:00Z", "04:31:00Z")
                response.read.return_value = json.dumps(comment).encode()
                with self.assertRaisesRegex(Denied, "QA_UPGRADE_WINDOW_CHANGED"):
                    upgrade.verify_live_writer(env, 900)

    def test_budget_transport_accepts_legacy_and_stateless_runner_tokens(self):
        comment = {"id": 123, "issue_url":
                   "https://api.github.com/repos/oasisbaklawa2006/oasis-supabase-core/issues/495"}
        # Synthetic credentials only. GitHub Actions uses installation access
        # tokens, including the newer stateless ghs_APPID_JWT form.
        tokens = ("ghs_testlegacy", "ghs_123_eyJhbGciOiJub25lIn0.dummy-payload.dummy_signature",
                  "opaque.token-123_~+/==")
        for token in tokens:
            with self.subTest(token_kind=tokens.index(token)), patch.object(
                    upgrade.http.client, "HTTPSConnection") as connect:
                connection = connect.return_value
                response = connection.getresponse.return_value
                response.status = 200
                response.read.return_value = json.dumps(comment).encode()
                env = {"GH_TOKEN": token, "APPROVAL_REFERENCE": "Core#495:QA-PARSER-APPROVED:123"}
                with patch("builtins.print") as report:
                    upgrade.verify_comment_transport(env)
                report.assert_called_once_with("QA_WRITER_REST_TRANSPORT_PASS")
                connection.request.assert_called_once_with(
                    "GET", "/repos/oasisbaklawa2006/oasis-supabase-core/issues/comments/123",
                    headers={"Authorization": "Bearer " + token,
                             "Accept": "application/vnd.github+json",
                             "User-Agent": "oasis-genie-qa-budget-upgrade",
                             "X-GitHub-Api-Version": "2022-11-28"})
                connection.close.assert_called_once_with()

    def test_budget_transport_rejects_wrong_issue_and_unbound_comment(self):
        env = {"GH_TOKEN": "ghs_testlegacy", "APPROVAL_REFERENCE": "Core#495:QA-PARSER-APPROVED:123"}
        with patch.object(upgrade.http.client, "HTTPSConnection") as connect:
            response = connect.return_value.getresponse.return_value
            response.status = 200
            response.read.return_value = json.dumps({"id": 124}).encode()
            with self.assertRaisesRegex(Denied, "QA_UPGRADE_WINDOW_ID_DRIFT"):
                upgrade.verify_comment_transport(env)
            response.read.return_value = json.dumps({"id": 123, "issue_url":
                "https://api.github.com/repos/oasisbaklawa2006/oasis-supabase-core/issues/496"}).encode()
            with self.assertRaisesRegex(Denied, "QA_UPGRADE_WINDOW_WRONG_ISSUE"):
                upgrade.verify_comment_transport(env)
            connect.reset_mock()
            with self.assertRaisesRegex(Denied, "QA_UPGRADE_TRANSPORT_REFERENCE_INVALID"):
                upgrade.verify_comment_transport(dict(env, APPROVAL_REFERENCE="123"))
            connect.assert_not_called()

    def test_budget_failed_apply_observation_distinguishes_absent_and_installed(self):
        env = {}
        bodies = ["trigger", "rpc"]
        digest = "a" * 64
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "schema-observed.json"
            with patch.object(upgrade, "db", return_value='{"schema":false,"rpc_count":0}') as read:
                self.assertEqual(upgrade.observe_schema(env, bodies, output, digest),
                                 {"schema_state": "ABSENT", "schema": False, "rpc_count": 0})
                read.assert_called_once_with(upgrade.SCHEMA_BEFORE, env)
            with patch.object(upgrade, "db", side_effect=[
                    '{"schema":true,"rpc_count":1}', '{"actual":"catalog"}']) as read, patch.object(
                    upgrade, "validate_after", return_value={"rows": 0}) as validate:
                self.assertEqual(upgrade.observe_schema(env, bodies, output, digest),
                                 {"schema_state": "INSTALLED", "rows": 0})
                self.assertEqual(read.call_count, 2)
                validate.assert_called_once_with({"actual": "catalog"}, bodies)
            for partial, schema, count in (
                    ('{"schema":true,"rpc_count":0}', True, 0),
                    ('{"schema":false,"rpc_count":1}', False, 1),
                    ('{"schema":true,"rpc_count":2}', True, 2),
                    ('{"schema":1,"rpc_count":true}', None, None),
                    ('{"schema":"private-data","rpc_count":-1,"extra":"private-data"}', None, None),
                    ('[]', None, None)):
                output.unlink(missing_ok=True)
                with self.subTest(partial=partial), patch.object(
                        upgrade, "db", return_value=partial) as read, self.assertRaisesRegex(
                        Denied, "QA_BUDGET_SCHEMA_PARTIAL_OR_UNKNOWN"):
                    upgrade.observe_schema(env, bodies, output, digest)
                read.assert_called_once_with(upgrade.SCHEMA_BEFORE, env)
                self.assertEqual(json.loads(output.read_text()), {
                    "schema_state": "PARTIAL_OR_UNKNOWN", "schema": schema,
                    "rpc_count": count, "sql_sha256": digest,
                })
            with patch.object(upgrade, "db", side_effect=[
                    '{"schema":true,"rpc_count":1}', Denied("QA_DATABASE_READ_FAILED")]):
                with self.assertRaisesRegex(Denied, "QA_DATABASE_READ_FAILED"):
                    upgrade.observe_schema(env, bodies, output, digest)
                self.assertEqual(json.loads(output.read_text()), {
                    "schema_state": "PARTIAL_OR_UNKNOWN", "schema": True,
                    "rpc_count": 1, "sql_sha256": digest,
                })

    def test_budget_partial_observation_main_does_not_report_pass(self):
        # Exercise the actual entry-point logic; a rejected catalog must leave
        # its evidence on disk, never claim a completed preservation snapshot.
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "schema-observed.json"
            with patch.object(upgrade.sys, "argv", ["upgrade", "schema-observe", str(output)]), patch.dict(
                    upgrade.os.environ, {"QA_CA_CERT_PEM": "synthetic", "QA_DATABASE_URL": "synthetic"}), patch.object(
                    upgrade, "validate_context"), patch.object(upgrade, "assert_exact_main"), patch.object(
                    upgrade, "validate_target"), patch.object(upgrade, "scope"), patch.object(
                    upgrade, "source_sql", return_value=("", "a" * 64, [])), patch.object(
                    upgrade, "snapshot", return_value=upgrade.BASELINE), patch.object(
                    upgrade, "db", return_value='{"schema":true,"rpc_count":0}'), patch("builtins.print") as report:
                with self.assertRaisesRegex(Denied, "QA_BUDGET_SCHEMA_PARTIAL_OR_UNKNOWN"):
                    upgrade.main()
                report.assert_not_called()
            self.assertEqual(json.loads(output.read_text()), {
                "schema_state": "PARTIAL_OR_UNKNOWN", "schema": True,
                "rpc_count": 0, "sql_sha256": "a" * 64,
            })

    def test_budget_live_writer_transport_denials(self):
        env = {"WINDOW_REFERENCE": "123", "GH_TOKEN": "test_token"}
        with patch.object(upgrade.http.client, "HTTPSConnection") as connect:
            for reference in ("", "0", "01", "123/456", "123?x=1", "123\n", "123;id"):
                with self.subTest(reference=reference), self.assertRaisesRegex(
                        Denied, "QA_UPGRADE_WINDOW_REFERENCE_INVALID"):
                    upgrade.verify_live_writer(dict(env, WINDOW_REFERENCE=reference), 900)
            for token in ("", "token\r\nInjected: value", "token value", "token\tvalue",
                          "token\x00value", "token=value", "token:invalid", "tökén"):
                with self.subTest(token=token), self.assertRaisesRegex(
                        Denied, "QA_UPGRADE_WINDOW_TOKEN_REQUIRED"):
                    upgrade.verify_live_writer(dict(env, GH_TOKEN=token), 900)
            connect.assert_not_called()
            connection = connect.return_value
            response = connection.getresponse.return_value
            for status in (301, 302, 307, 401, 403, 404, 500):
                response.status = status
                response.read.reset_mock()
                connection.request.reset_mock()
                connection.close.reset_mock()
                with self.subTest(status=status), self.assertRaisesRegex(
                        Denied, "QA_UPGRADE_WINDOW_READ_FAILED"):
                    upgrade.verify_live_writer(env, 900)
                connection.request.assert_called_once()
                response.read.assert_not_called()
                connection.close.assert_called_once_with()
            response.status = 200
            for body in (b"not-json", b"[]", b"x" * 1_048_577):
                response.read.return_value = body
                connection.close.reset_mock()
                with self.assertRaisesRegex(Denied, "QA_UPGRADE_WINDOW_READ_FAILED"):
                    upgrade.verify_live_writer(env, 900)
                connection.close.assert_called_once_with()
            response.read.side_effect = TimeoutError("test_token")
            with self.assertRaisesRegex(Denied, "^QA_UPGRADE_WINDOW_READ_FAILED$"):
                upgrade.verify_live_writer(env, 900)

    def test_budget_upgrade_literal_sql_and_exact_fingerprint(self):
        from unittest.mock import MagicMock
        ddl, _, _ = upgrade.source_sql()
        cursor = MagicMock()
        cursor.fetchone.return_value = ('{"synthetic":true}',)
        fingerprint = upgrade.execute_protected_census(cursor)
        cursor.execute.assert_called_once_with(transport.census_select())
        self.assertEqual(fingerprint, hashlib.sha256(b'{"synthetic":true}\n').hexdigest())
        cursor.reset_mock()
        upgrade.execute_budget_ddl(cursor)
        cursor.execute.assert_called_once_with(ddl)
        # A tampered runtime SQL mirror cannot be executed by the upgrade.
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "budget.sql"
            path.write_text(upgrade.SQL_PATH.read_text().replace(
                "CREATE SCHEMA genie_qa_parser_budget;",
                "CREATE SCHEMA unexpected_schema;"))
            with patch.object(upgrade, "SQL_PATH", path), self.assertRaisesRegex(
                    Denied, "QA_BUDGET_SQL_MIRROR_DRIFT"):
                upgrade.source_sql()
        with patch.object(upgrade, "census_select", return_value="SELECT 1"), self.assertRaisesRegex(
                Denied, "QA_CENSUS_SQL_MIRROR_DRIFT"):
            upgrade.source_sql()

    def test_budget_upgrade_preflight_and_context_denials(self):
        ddl, digest, bodies = upgrade.source_sql()
        self.assertIn("CREATE SCHEMA genie_qa_parser_budget", ddl)
        self.assertEqual(len(bodies), 2)
        self.assertEqual(digest, hashlib.sha256(upgrade.SQL_PATH.read_bytes()).hexdigest())
        upgrade.validate_before({"schema": False, "rpc_count": 0})
        with self.assertRaises(Denied):
            upgrade.validate_before({"schema": True, "rpc_count": 0})
        with self.assertRaises(Denied):
            upgrade.validate_context({"GITHUB_EVENT_NAME": "pull_request"})
        sha = "a" * 40
        ctx = {"GITHUB_ACTIONS": "true", "GITHUB_EVENT_NAME": "workflow_dispatch",
               "GITHUB_REPOSITORY": "oasisbaklawa2006/oasis-supabase-core",
               "GITHUB_REF": "refs/heads/main", "GITHUB_SHA": sha, "EXPECTED_SHA": sha,
               "GITHUB_WORKFLOW_SHA": sha,
               "GITHUB_WORKFLOW_REF": "oasisbaklawa2006/oasis-supabase-core/.github/workflows/genie-qa-parser-budget-upgrade.yml@refs/heads/main"}
        upgrade.validate_context(ctx)
        for name, value in (("GITHUB_WORKFLOW_REF", "another-workflow"), ("GITHUB_WORKFLOW_SHA", "b" * 40)):
            with self.assertRaises(Denied):
                upgrade.validate_context(dict(ctx, **{name: value}))
        with patch.object(upgrade, "assert_exact_main") as guard:
            with self.assertRaises(Denied):
                upgrade.apply_schema({"PGDATABASE": "postgresql://postgres:x@db.skhpmltfjgqitntkmclb.supabase.co:5432/postgres"},
                                     {})
            guard.assert_not_called()

    def test_denial_layer_is_verified(self):
        handler = {"ok": False, "error": "unauthorized"}
        gateway = {"message": "Invalid JWT"}
        smoke.verify_response(401, gateway, 401, None, "invalid_jwt")
        smoke.verify_response(401, handler, 401, None, "ineligible")
        for body, label in ((handler, "invalid_jwt"), (gateway, "ineligible"),
                            ({"message": "Invalid API key"}, "invalid_jwt"),
                            ({"message": "Missing authorization header"}, "invalid_jwt")):
            with self.assertRaises(Denied):
                smoke.verify_response(401, body, 401, None, label)

    def test_validation_probes_reject_generic_gateway_errors(self):
        errors = {"missing_text": "text is required", "spoofed_png": "media content does not match declared mime_type",
                  "unsupported_xls": "unsupported document mime_type"}
        for label, error in errors.items():
            smoke.verify_response(400, {"ok": False, "error": error}, 400, None, label)
            with self.assertRaises(Denied):
                smoke.verify_response(400, {"message": error}, 400, None, label)

    def test_release_hold_and_reviewed_credential_and_access_pins(self):
        digest = "a" * 64
        access = "b" * 64
        reference = "Core#495:QA-PARSER-APPROVED:123"
        entries = [{"name": "GEMINI_API_KEY", "value": digest},
                   {"name": "GENIE_QA_PARSER_ACCESS", "value": access}]
        env = {"QA_GEMINI_APPROVAL_REFERENCE": reference, "APPROVAL_REFERENCE": reference,
               "QA_GEMINI_APPROVED_DIGEST": digest, "QA_CREDENTIAL_TAG_KEY": "c" * 64,
               "QA_APPROVED_ACCESS_DIGEST": access}
        rows = {slug: {"slug": slug, "version": version, "ezbr_sha256": checksum,
                       "status": "ACTIVE", "verify_jwt": False}
                for slug, (version, checksum) in inv.BUNDLES.items()}
        rows["ai-order-parse"] = {"id": "12345678-1234-1234-1234-123456789abc",
                                  "slug": "ai-order-parse", "version": 2, "status": "ACTIVE",
                                  "verify_jwt": True, "ezbr_sha256": "d" * 64}
        with patch.dict(os.environ, env), patch.object(inv, "management", return_value=entries), patch.object(inv, "function_inventory", return_value=rows):
            for phase in ("before", "after", "smoke"):
                with self.assertRaises(Denied):
                    inv.snapshot(phase)
            _, tag = inv.approved_credential(entries)
            with patch.dict(os.environ, {"QA_APPROVED_CREDENTIAL_TAG": tag}):
                result = inv.snapshot("smoke")
                self.assertIn(rows["ai-order-parse"], result["functions"])
                self.assertNotIn(access, str(result))
                with patch.dict(os.environ, {"QA_APPROVED_ACCESS_DIGEST": "e" * 64}):
                    with self.assertRaises(Denied):
                        inv.snapshot("smoke")

    def test_snapshot_phase_enforces_parser_version_after_hold_and_smoke_checks(self):
        digest = "a" * 64
        access = "b" * 64
        reference = "Core#495:QA-PARSER-APPROVED:123"
        entries = [{"name": "GEMINI_API_KEY", "value": digest}]
        env = {"QA_GEMINI_APPROVAL_REFERENCE": reference, "APPROVAL_REFERENCE": reference,
               "QA_GEMINI_APPROVED_DIGEST": digest, "QA_CREDENTIAL_TAG_KEY": "c" * 64,
               "QA_APPROVED_ACCESS_DIGEST": access}
        rows = {slug: {"slug": slug, "version": version, "ezbr_sha256": checksum,
                       "status": "ACTIVE", "verify_jwt": False}
                for slug, (version, checksum) in inv.BUNDLES.items()}
        parser = {"id": "12345678-1234-1234-1234-123456789abc",
                  "slug": "ai-order-parse", "version": 1, "status": "ACTIVE",
                  "verify_jwt": True, "ezbr_sha256": "d" * 64}
        rows["ai-order-parse"] = parser
        with patch.dict(os.environ, env), patch.object(
                inv, "management", return_value=entries), patch.object(
                inv, "function_inventory", return_value=rows):
            self.assertIn(parser, inv.snapshot("after")["functions"])
            parser["version"] = 2
            with self.assertRaisesRegex(Denied, "PARSER_FIRST_VERSION_INVALID"):
                inv.snapshot("after")
            entries.append({"name": "GENIE_QA_PARSER_ACCESS", "value": access})
            _, tag = inv.approved_credential(entries)
            with patch.dict(os.environ, {"QA_APPROVED_CREDENTIAL_TAG": tag}):
                self.assertIn(parser, inv.snapshot("smoke")["functions"])
                parser["version"] = 1
                with self.assertRaisesRegex(Denied, "PARSER_VERSION_INVALID"):
                    inv.snapshot("smoke")

    def test_xlsx_requires_approved_manifest_before_requests(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            for name, _, mime in smoke.MEDIA:
                if mime != smoke.MIME_XLSX:
                    (directory / name).write_bytes(b"synthetic")
            manifest = {name: hashlib.sha256(b"synthetic").hexdigest()
                        for name, _, _ in smoke.MEDIA}
            data = json.dumps(manifest).encode()
            (directory / "manifest.json").write_bytes(data)
            with self.assertRaises(Denied):
                smoke.verified_media(directory, hashlib.sha256(data).hexdigest())

    def test_exact_request_encoding_and_transport_binding(self):
        first = {"text": "सिंथेटिक", "mode": "text"}
        second = {"mode": "text", "text": "सिंथेटिक"}
        self.assertEqual(smoke.request_bytes(first), smoke.request_bytes(second))
        self.assertEqual(json.loads(smoke.request_bytes(first)), first)
        with patch.object(smoke, "http", return_value=(200, {"ok": True, "lines": []})) as http:
            smoke.probe("synthetic-public", "text", "synthetic-token", first, 200, [])
            http.assert_called_once_with(smoke.ENDPOINT, smoke.headers("synthetic-public", "synthetic-token"),
                                         raw=smoke.request_bytes(first), method="POST", timeout=110)
        with self.assertRaises(Denied):
            smoke.request_bytes({"text": "x" * smoke.MAX_QA_REQUEST_BYTES})
        with self.assertRaises(ValueError):
            smoke.request_bytes({"quantity": float("nan")})

    def test_approved_request_plan_is_data_only(self):
        cases = [(name, smoke.media_request(name, mode, mime, name.encode()), [])
                 for name, mode, mime in smoke.MEDIA]
        with patch.object(smoke, "verified_media", return_value=cases) as verified, patch.object(smoke, "http") as http:
            plan = smoke.approved_request_digests(Path("/synthetic"), "a" * 64)
            verified.assert_called_once_with(Path("/synthetic"), "a" * 64)
            http.assert_not_called()
            self.assertEqual(set(plan), {"text_sha", "png_sha", "pdf_sha", "wav_sha", "xlsx_sha"})
            self.assertEqual(plan["text_sha"], hashlib.sha256(smoke.request_bytes(smoke.ORDER)).hexdigest())
            self.assertEqual(len(set(plan.values())), 5)
            with patch.object(smoke, "verified_media", return_value=[cases[0]] * 4):
                with self.assertRaises(Denied):
                    smoke.approved_request_digests(Path("/synthetic"), "a" * 64)

    def test_smoke_bundle_requires_exact_reviewed_pin(self):
        identity = "12345678-1234-1234-1234-123456789abc"
        digest = "a" * 64
        parser = {"id": identity, "slug": "ai-order-parse", "version": 2,
                  "status": "ACTIVE", "verify_jwt": True, "ezbr_sha256": digest}
        inventory = {"functions": [parser]}
        with patch.dict(os.environ, {"QA_APPROVED_PARSER_BUNDLE": identity + ":2:" + digest}), patch.object(inv, "snapshot", return_value=inventory):
            self.assertEqual(inv.smoke_snapshot()["parser"], parser)
            for field, value in (("id", "wrong"), ("ezbr_sha256", "b" * 64),
                                 ("verify_jwt", False), ("status", "INACTIVE"),
                                 ("version", 1), ("version", 3), ("version", 2.0)):
                original = parser[field]
                parser[field] = value
                with self.assertRaises(Denied):
                    inv.smoke_snapshot()
                parser[field] = original
        for version in ("1", "3", "02"):
            with patch.dict(os.environ, {"QA_APPROVED_PARSER_BUNDLE": identity + ":" + version + ":" + digest}), patch.object(inv, "snapshot") as read:
                with self.assertRaisesRegex(Denied, "QA_PARSER_PIN_INVALID"):
                    inv.smoke_snapshot()
                read.assert_not_called()

    def test_first_release_and_bounded_smoke_versions_are_distinct(self):
        parser = {"id": "12345678-1234-1234-1234-123456789abc",
                  "slug": "ai-order-parse", "version": 1, "status": "ACTIVE",
                  "verify_jwt": True, "ezbr_sha256": "d" * 64}
        inv.validate_parser(parser)
        with self.assertRaises(Denied):
            inv.validate_parser(parser, expected_version=2)
        parser["version"] = 2
        inv.validate_parser(parser, expected_version=2)
        with self.assertRaises(Denied):
            inv.validate_parser(parser)

    def test_observe_retains_failed_parser_metadata(self):
        with patch.object(inv, "function_inventory", return_value={"ai-order-parse": {
            "id": "a" * 36, "slug": "ai-order-parse", "status": "INACTIVE",
            "version": 1, "verify_jwt": False, "ezbr_sha256": "b" * 64
        }}):
            observed = inv.observed_parser()
            self.assertTrue(observed["parser_present"])
            self.assertFalse(observed["parser"]["verify_jwt"])

    def test_response_rejects_invalid_and_invented_lines(self):
        line = {"productName": "Synthetic Genie Cashew", "quantity": 9, "uom": "kg"}
        smoke.verify_response(200, {"ok": True, "lines": [line]}, 200, smoke.EXPECTED, "text")
        for value in (True, "9", float("nan"), -9, 10):
            with self.assertRaises(Denied):
                smoke.verify_response(200, {"ok": True, "lines": [dict(line, quantity=value)]},
                                      200, smoke.EXPECTED, "text")
        with self.assertRaises(Denied):
            smoke.verify_response(401, {"ok": True, "lines": [line]}, 401, None, "deny")

    def test_release_artifact_and_shared_dependency_guards(self):
        root = Path(__file__).resolve().parents[2]
        release = (root / ".github/workflows/genie-qa-parser-release.yml").read_text(encoding="utf-8")
        offline = (root / ".github/workflows/genie-qa-parser-offline.yml").read_text(encoding="utf-8")
        self.assertIn("path: reviewed-preflight\n          merge-multiple: true", release)
        self.assertIn("name: Record sanitized deployment evidence\n        if: always() && inputs.deploy == true", release)
        for dependency in ("negative_http_transport.py", "verify_qa_target.py", "forward_preservation.sql"):
            self.assertIn("scripts/genie-qa/" + dependency, offline)

    def test_distinct_company_scope(self):
        with patch.object(smoke, "identity", side_effect=[("a", "company"), ("b", "company"), ("c", None)]):
            with self.assertRaises(Denied):
                smoke.verify_identities("public", ("a", "b", "c"))


if __name__ == "__main__":
    unittest.main()
