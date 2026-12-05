import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "genie-qa"))
import negative_http_transport as neg
import parser_function_versions as versions
import parser_smoke_lifecycle as lifecycle
import parser_smoke_state as state


def inventory(count):
    return {slug: dict(zip(versions.FIELDS, (identity, slug, version + count,
                                           "ACTIVE", jwt, digest)))
            for slug, (identity, version, jwt, digest) in versions.START.items()}


class FunctionVersionTests(unittest.TestCase):
    def test_secret_post_and_delete_keep_exact_code_identity(self):
        for count in (0, 1, 2):
            self.assertEqual(len(versions.validate(inventory(count), count)), 4)
            for wrong in (count - 1, count + 1):
                with self.assertRaises(neg.Denied):
                    versions.validate(inventory(wrong), count)

    def test_every_identity_security_field_and_function_set_stays_pinned(self):
        for count in (0, 1, 2):
            for slug in versions.START:
                for field, value in (("id", "foreign"), ("slug", "foreign"),
                                     ("version", 99), ("version", True), ("version", 4.0),
                                     ("status", "INACTIVE"), ("verify_jwt", not inventory(count)[slug]["verify_jwt"]),
                                     ("verify_jwt", 1), ("ezbr_sha256", "f" * 64)):
                    rows = inventory(count)
                    rows[slug][field] = value
                    with self.subTest(count=count, slug=slug, field=field, value=value):
                        with self.assertRaises(neg.Denied):
                            versions.validate(rows, count)
            for rows in ({}, {**inventory(count), "foreign": {}},
                         {k: v for k, v in inventory(count).items() if k != "msg91-otp"}):
                with self.assertRaises(neg.Denied):
                    versions.validate(rows, count)
        for invalid in (-1, 3, True, 1.0, "1"):
            with self.assertRaises(neg.Denied):
                versions.validate(inventory(0), invalid)

    def test_negative_recertification_requires_exact_reviewed_start(self):
        with patch.dict(os.environ, {"QA_APPROVED_PARSER_BUNDLE": versions.PIN}), patch.object(
                neg, "management", return_value=[]), patch.object(
                neg, "function_inventory", return_value=inventory(0)) as functions:
            neg.inventory()
            neg.exact_function_set()
            functions.return_value = inventory(1)
            with self.assertRaises(neg.Denied):
                neg.inventory()
            with self.assertRaises(neg.Denied):
                neg.exact_function_set()
            functions.return_value = inventory(0)
            functions.return_value = {**inventory(0), "genie-qa-negative-synthetic": {}}
            neg.inventory()  # The temporary negative probe exists mid-run.
            with self.assertRaises(neg.Denied):
                neg.exact_function_set()  # It must be absent at the boundary.
            functions.return_value = inventory(0)
            with patch.object(neg, "management", return_value=[{"name": "GENIE_QA_PARSER_ACCESS"}]):
                with self.assertRaises(neg.Denied):
                    neg.inventory()
        with patch.dict(os.environ, {"QA_APPROVED_PARSER_BUNDLE": ""}), patch.object(
                neg, "management", return_value=[]), patch.object(neg, "function_inventory", return_value={}):
            with self.assertRaisesRegex(neg.Denied, "QA_RECYCLE_PIN_REQUIRED"):
                neg.inventory(1)

    def test_private_records_bind_phase_to_original_run_and_release(self):
        # POSIX ownership and O_NOFOLLOW are exercised on the actual Ubuntu CI.
        if os.name != "posix":
            self.skipTest("runner ownership and no-follow state require POSIX")
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, {
                "RUNNER_TEMP": tmp, "QA_SMOKE_RUN_ID": "00000000-0000-4000-8000-000000000001",
                "EXPECTED_SHA": "a" * 40}, clear=True):
            private = state.directory(os.environ)
            self.assertEqual(lifecycle.recycle_count(), 0)
            state.create(private)
            lifecycle.record_recycle("POST-ATTEMPT")
            with self.assertRaisesRegex(neg.Denied, "QA_RECYCLE_POST_OUTCOME_UNCERTAIN"):
                lifecycle.recycle_count()
            lifecycle.record_recycle("POST")
            self.assertEqual(lifecycle.recycle_count(), 1)
            with patch.dict(os.environ, {"QA_SMOKE_RUN_ID": "foreign"}):
                with self.assertRaisesRegex(neg.Denied, "QA_RECYCLE_RECORD_BINDING_INVALID"):
                    lifecycle.recycle_count()
            with patch.dict(os.environ, {"EXPECTED_SHA": "b" * 40}):
                with self.assertRaisesRegex(neg.Denied, "QA_RECYCLE_RECORD_BINDING_INVALID"):
                    lifecycle.recycle_count()
            lifecycle.record_recycle("DELETE")
            self.assertEqual(lifecycle.recycle_count(), 2)
            with self.assertRaises(FileExistsError):
                lifecycle.record_recycle("POST")
            state.remove(private)
            self.assertFalse(private.exists())

    def test_failed_post_does_not_authorize_a_version_advance(self):
        with patch.dict(os.environ, {"RUNNER_TEMP": tempfile.gettempdir(),
                                    "SUPABASE_ACCESS_TOKEN": "synthetic"}), patch.object(
                lifecycle, "recycle_count", return_value=0), patch.object(
                versions, "validate"), patch.object(neg, "function_inventory"), patch.object(
                lifecycle, "record_recycle") as record, patch.object(neg, "http", return_value=(403, {})):
            with self.assertRaisesRegex(neg.Denied, "QA_SMOKE_SECRET_MUTATION_FAILED"):
                lifecycle.mutate_secrets("POST", [{"name": name, "value": "synthetic"}
                                                 for name in lifecycle.NAMES])
            record.assert_called_once_with("POST-ATTEMPT")

    def test_real_phase_records_reconcile_both_successful_and_failed_probes(self):
        if os.name != "posix":
            self.skipTest("runner ownership and no-follow state require POSIX")
        for outcome in ("success", "failure"):
            with self.subTest(outcome=outcome), tempfile.TemporaryDirectory() as tmp:
                run = "00000000-0000-4000-8000-000000000001"
                env = {"RUNNER_TEMP": tmp, "QA_SMOKE_RUN_ID": run, "EXPECTED_SHA": "a" * 40,
                       "SUPABASE_ACCESS_TOKEN": "synthetic", "QA_APPROVED_PARSER_BUNDLE": versions.PIN,
                       "QA_APPROVED_CREDENTIAL_TAG": "b" * 64, "QA_SMOKE_PROBE_OUTCOME": outcome}
                held = {"GEMINI_API_KEY": "a" * 64}
                current = dict(held)
                rows = inventory(0)
                values = lifecycle.binding(run, ["00000000-0000-4000-8000-000000000002",
                                                 "00000000-0000-4000-8000-000000000003"],
                                           "2026-12-05T11:30:00Z")
                operations = []
                def http(url, headers, body, *, method, timeout):
                    operations.append(method)
                    if method == "POST":
                        current.update(lifecycle.value_digests(values))
                    else:
                        for name in lifecycle.NAMES:
                            current.pop(name)
                    for row in rows.values():
                        row["version"] += 1
                    return 204, None
                with patch.dict(os.environ, env, clear=True), patch.object(
                        lifecycle, "secrets_map", side_effect=lambda: dict(current)), patch.object(
                        neg, "function_inventory", side_effect=lambda: rows), patch.object(
                        neg, "management", side_effect=lambda path: [{"name": k, "value": v}
                                                                    for k, v in current.items()]), patch.object(
                        neg, "http", side_effect=http), patch.object(
                        lifecycle.inv, "approved_credential", return_value=("approved", "b" * 64)), patch.object(
                        lifecycle, "cleanup") as cleanup, patch.object(
                        lifecycle, "service_key", return_value="synthetic"), patch.object(
                        neg, "public_key", return_value="synthetic"), patch.object(
                        neg, "assert_exact_main"), patch.object(lifecycle, "review", return_value=lifecycle.utc("2099-01-01T00:00:00Z")), patch.object(
                        lifecycle, "check_isolation"), patch.object(
                        lifecycle, "ledger", return_value=[{"run_id": run, "reserved_mask": 63}]), patch.object(
                        lifecycle, "recover_values", return_value=values):
                    private = state.directory(env)
                    state.create(private)
                    state.write(private, "intent.json", {"run_id": run, "release_sha": env["EXPECTED_SHA"],
                                "held_sha256": lifecycle.inventory_digest(held)})
                    lifecycle.write_revocation_proof(private, run, env, values)
                    lifecycle.mutate_secrets("POST", [{"name": k, "value": v} for k, v in values.items()])
                    active = lifecycle.active_inventory(held, values)
                    state.write(private, "active.json", {"run_id": run, "release_sha": env["EXPECTED_SHA"],
                                "snapshot_sha256": lifecycle.inventory_digest(active)})
                    state.write(private, "sessions.json", {"run_id": run, "release_sha": env["EXPECTED_SHA"],
                                "expires_at": "2026-12-05T11:30:00Z", "sessions": [
                                    ["00000000-0000-4000-8000-00000000000" + str(i), "header.payload.sig" + str(i)]
                                    for i in (2, 3, 4)]})
                    if outcome == "success":
                        lifecycle.finalize({}, run, env)
                    else:
                        with self.assertRaisesRegex(neg.Denied, "QA_SMOKE_PROBE_NOT_CERTIFIED"):
                            lifecycle.finalize({}, run, env)
                    self.assertEqual(operations, ["POST", "DELETE"])
                    self.assertEqual(current, held)
                    versions.validate(rows, 2)
                    self.assertFalse(private.exists())
                    cleanup.assert_called_once()

    def test_emergency_revocation_is_not_blocked_by_function_drift(self):
        digests = {name: "a" * 64 for name in lifecycle.NAMES}
        with patch.object(lifecycle, "secrets_map", side_effect=[digests, {}]), patch.object(
                lifecycle, "mutate_secrets") as change, patch.object(versions, "validate") as check:
            lifecycle.revoke_expected(digests)
            change.assert_called_once_with("DELETE", list(lifecycle.NAMES))
            check.assert_not_called()

    def test_uncertain_remote_post_is_revoked_without_certifying_its_counter(self):
        if os.name != "posix":
            self.skipTest("runner ownership and no-follow state require POSIX")
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, {
                "RUNNER_TEMP": tmp, "QA_SMOKE_RUN_ID": "00000000-0000-4000-8000-000000000001",
                "EXPECTED_SHA": "a" * 40, "SUPABASE_ACCESS_TOKEN": "synthetic"}, clear=True):
            private = state.directory(os.environ)
            state.create(private)
            values = dict(zip(lifecycle.NAMES, ("synthetic-access", "synthetic-run")))
            digests = lifecycle.value_digests(values)
            current = {}
            operations = []
            def ambiguous_post(url, headers, body, *, method, timeout):
                operations.append(method)
                if method == "POST":
                    # Model a remote commit followed by an error response.
                    current.update(digests)
                    return 503, None
                current.clear()
                return 204, None
            with patch.object(neg, "function_inventory", return_value=inventory(0)), patch.object(
                    neg, "http", side_effect=ambiguous_post), patch.object(
                    lifecycle, "secrets_map", side_effect=lambda: dict(current)):
                with self.assertRaisesRegex(neg.Denied, "QA_SMOKE_SECRET_MUTATION_FAILED"):
                    lifecycle.mutate_secrets("POST", [{"name": k, "value": v} for k, v in values.items()])
                self.assertEqual(current, digests)
                lifecycle.revoke_expected(digests)
                self.assertEqual(current, {})
                self.assertEqual(operations, ["POST", "DELETE"])
                with self.assertRaisesRegex(neg.Denied, "QA_RECYCLE_POST_OUTCOME_UNCERTAIN"):
                    lifecycle.recycle_count()
            state.remove(private)

    def test_active_snapshot_pins_run_secrets_provider_tag_and_exact_increment(self):
        original = {"GEMINI_API_KEY": "a" * 64}
        values = dict(zip(lifecycle.NAMES, ("synthetic-access", "synthetic-run")))
        active = {**original, **lifecycle.value_digests(values)}
        with patch.dict(os.environ, {"QA_APPROVED_PARSER_BUNDLE": versions.PIN,
                                    "QA_APPROVED_CREDENTIAL_TAG": "b" * 64}), patch.object(
                lifecycle, "secrets_map", return_value=active), patch.object(
                lifecycle, "recycle_count", return_value=1), patch.object(
                neg, "function_inventory", return_value=inventory(1)) as functions, patch.object(
                neg, "management"), patch.object(lifecycle.inv, "approved_credential", return_value=("approved", "b" * 64)):
            self.assertEqual(len(lifecycle.active_inventory(original, values)["functions"]), 4)
            for count in (0, 2):
                functions.return_value = inventory(count)
                with self.assertRaises(neg.Denied):
                    lifecycle.active_inventory(original, values)
            functions.return_value = inventory(1)
            with patch.object(lifecycle, "secrets_map", return_value={**active, "foreign": "c" * 64}):
                with self.assertRaises(neg.Denied):
                    lifecycle.active_inventory(original, values)
            with patch.dict(os.environ, {"QA_APPROVED_CREDENTIAL_TAG": "c" * 64}):
                with self.assertRaises(neg.Denied):
                    lifecycle.active_inventory(original, values)


if __name__ == "__main__":
    unittest.main()
