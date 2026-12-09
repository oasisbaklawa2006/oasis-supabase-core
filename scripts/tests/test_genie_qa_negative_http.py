import os
import sys
import unittest
import hashlib
import base64
import tempfile
import types
from pathlib import Path
from unittest.mock import MagicMock, patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/genie-qa"))
import negative_http_transport as t

class TransportTests(unittest.TestCase):
    def test_reject_wrong_host(self):
        for url in ("https://tcxvcatsqqertcnycuop.supabase.co/auth/v1/user",
                    "https://skhpmltfjgqitntkmclb.supabase.co.evil.test/auth/v1/user",
                    "https://api.supabase.com/v1/projects/tcxvcatsqqertcnycuop/secrets"):
            with self.assertRaisesRegex(t.Denied, "HTTP_TARGET_DENIED"):
                t.http(url)

    def test_redirect_denied(self):
        self.assertIsNone(t.NoRedirect().redirect_request(None, None, 302, "", {}, "https://evil.test"))

    def test_activation_and_openai_secret_denied(self):
        for name in ("QA_MSG91_PROVIDER_ENABLED", "MSG91_AUTH_KEY", "OPENAI_API_KEY"):
            with patch.object(t, "management", return_value=[{"name": name}]):
                with self.assertRaisesRegex(t.Denied, "ACTIVATION_OR_PROHIBITED_SECRET_PRESENT"):
                    t.inventory()

    def test_inventory_exact_repin_and_field_denials(self):
        expected = {"msg91-otp": (20, "47b2b980f89ec5a813dc72e5c4de29128dfb1b4a457ee56d57a3eed3cd5c034f"),
                    "buyer-login-gateway": (12, "ebb2a2615f9045e2a71b9a9a0c9e1cba7e503523da1812643e7791e1b3dc0398"),
                    "msg91-session-bridge": (18, "47c64fb7996548e59301cff7bfe2886a9e06a3bb41b0ff168676abfd8c0d5ee3")}
        self.assertEqual(t.BUNDLES, expected)
        metadata = {slug: {"slug": slug, "version": version, "ezbr_sha256": digest,
                          "status": "ACTIVE", "verify_jwt": False}
                    for slug, (version, digest) in expected.items()}
        def read(path):
            return [] if path == "secrets" else metadata[path.split("/", 1)[1]]
        with patch.object(t, "management", side_effect=read):
            t.inventory()
            for slug, (version, digest) in expected.items():
                for field, wrong, label in (("version", version - 1, "version"),
                                             ("version", version + 1, "version"),
                                             ("version", float(version), "version"),
                                             ("ezbr_sha256", "0" * 64, "hash"),
                                             ("status", "INACTIVE", "status"),
                                             ("verify_jwt", True, "jwt"),
                                             ("slug", "wrong", "identity")):
                    with self.subTest(slug=slug, field=field, wrong=wrong):
                        original = metadata[slug][field]
                        metadata[slug][field] = wrong
                        try:
                            with self.assertRaisesRegex(t.Denied, "QA_BUNDLE_DRIFT:" + slug + ":" + label):
                                t.inventory()
                        finally:
                            metadata[slug][field] = original
            t.inventory()

    def test_rotated_held_baseline_rejects_secret_version_and_unexpected_function_drift(self):
        import hashlib
        import parser_audio_diagnostic_contract as audio

        values = {"GEMINI_API_KEY": "b" * 64}
        aggregate = hashlib.sha256(audio.canonical(values)).hexdigest()
        rows = {slug: dict(zip(audio.FIELDS, (identity, slug, version, "ACTIVE", jwt, digest)))
                for slug, (identity, version, jwt, digest) in audio.START.items()}
        with patch.dict(os.environ, {"QA_APPROVED_PARSER_BUNDLE": audio.PIN}, clear=True), patch.object(
            audio, "HELD_INVENTORY_SHA", aggregate
        ), patch.object(t, "management", return_value=[{"name": k, "value": v} for k, v in values.items()]) as read, patch.object(
            t, "function_inventory", return_value=rows
        ) as inventory:
            t.inventory()
            t.exact_function_set()
            with self.assertRaisesRegex(t.Denied, "HELD_ONLY"):
                t.inventory(1)
            inventory.return_value = {**rows, "scratch": {}}
            t.inventory()
            with self.assertRaisesRegex(t.Denied, "FUNCTION_SET_DRIFT"):
                t.exact_function_set()
            inventory.return_value = {**rows, "ai-order-parse": {**rows["ai-order-parse"], "version": 8}}
            with self.assertRaisesRegex(t.Denied, "FUNCTION_DRIFT"):
                t.inventory()
            inventory.return_value = rows
            read.return_value = [{"name": "GEMINI_API_KEY", "value": "a" * 64}]
            with self.assertRaisesRegex(t.Denied, "HELD_INVENTORY_DRIFT"):
                t.inventory()

    def test_held_parser_requires_authenticated_eligible_handler_denial(self):
        buyer = "12345678-1234-1234-1234-123456789abc"
        company = "12345678-1234-1234-1234-123456789def"
        env = {"QA_APPROVED_PARSER_BUNDLE": buyer + ":1:" + "a" * 64,
               "QA_HELD_BUYER_JWT": "synthetic.session.fixture"}
        good = [(200, {"id": buyer}), (200, company), (401, {"ok": False, "error": "unauthorized"})]
        for result, label in ((good, None),
                              ([(401, {}), *good[1:]], "QA_HELD_BUYER_AUTH_FAILED"),
                              ([good[0], (200, None), good[2]], "QA_HELD_BUYER_INELIGIBLE"),
                              ([*good[:2], (401, {"message": "Invalid JWT"})], "QA_LIVE_PARSER_HOLD_NOT_PROVEN"),
                              ([*good[:2], (400, {"ok": False, "error": "text is required"})], "QA_LIVE_PARSER_HOLD_NOT_PROVEN")):
            with patch.dict(os.environ, env, clear=True), patch.object(t, "inventory"), patch.object(t, "exact_function_set"), patch.object(t, "http", side_effect=result) as request:
                if label:
                    with self.assertRaisesRegex(t.Denied, label):
                        t.verify_held_parser("sb_publishable_test")
                else:
                    t.verify_held_parser("sb_publishable_test")
                    self.assertEqual(request.call_count, 3)
                    self.assertEqual(request.call_args.args[0], t.BASE + "/functions/v1/ai-order-parse")
                    self.assertEqual(request.call_args.args[2], {"mode": "text"})
        with patch.dict(os.environ, {"QA_APPROVED_PARSER_BUNDLE": env["QA_APPROVED_PARSER_BUNDLE"]}, clear=True), patch.object(t, "inventory"), patch.object(t, "exact_function_set"), patch.object(t, "http") as request:
            with self.assertRaisesRegex(t.Denied, "QA_HELD_BUYER_SESSION_REQUIRED"):
                t.verify_held_parser("sb_publishable_test")
            request.assert_not_called()
        with patch.dict(os.environ, {}, clear=True), patch.object(t, "http") as request:
            t.verify_held_parser("sb_publishable_test")
            request.assert_not_called()

    def test_disposable_held_mode_explicit_and_no_fallback(self):
        pin = "12345678-1234-1234-1234-123456789abc:1:" + "a" * 64
        with patch.dict(os.environ, {}, clear=True):
            self.assertFalse(t.disposable_held_parser())
        with patch.dict(os.environ, {"QA_AUTHORIZATION": t.STANDARD_AUTHORIZATION,
                                     "QA_APPROVED_PARSER_BUNDLE": pin}, clear=True):
            self.assertFalse(t.disposable_held_parser())
        with patch.dict(os.environ, {"QA_AUTHORIZATION": t.DISPOSABLE_HELD_AUTHORIZATION}, clear=True):
            with self.assertRaisesRegex(t.Denied, "QA_PARSER_PIN_REQUIRED"):
                t.disposable_held_parser()
        with patch.dict(os.environ, {"QA_AUTHORIZATION": t.DISPOSABLE_HELD_AUTHORIZATION,
                                     "QA_APPROVED_PARSER_BUNDLE": pin}, clear=True):
            self.assertTrue(t.disposable_held_parser())
            with patch.dict(os.environ, {"QA_HELD_BUYER_JWT": "synthetic.token"}):
                with self.assertRaisesRegex(t.Denied, "QA_HELD_BUYER_MODE_AMBIGUOUS"):
                    t.disposable_held_parser()

    def test_disposable_held_template_bound_to_same_session_and_fixed_path(self):
        original = t.stage_probe("b"*24, "a"*64, 123456789)["index.ts"]
        alternate = t.stage_probe("b"*24, "a"*64, 123456789, held_parser=True)["index.ts"]
        self.assertIn("const HELD_PARSER_PROBE = false;", original)
        self.assertEqual(alternate, original.replace("const HELD_PARSER_PROBE = false;",
                                                     "const HELD_PARSER_PROBE = true;"))
        self.assertIn('Deno.env.get("GENIE_QA_PARSER_ACCESS") === undefined', alternate)
        self.assertIn('if (HELD_PARSER_PROBE) fixedPaths.push("/functions/v1/ai-order-parse");', alternate)
        self.assertIn('method: "POST", headers, body: JSON.stringify({mode: "text"})', alternate)
        self.assertIn('held.status === 401', alternate)
        self.assertIn('Object.keys(denied).length === 2', alternate)
        self.assertIn('denied.ok === false && denied.error === "unauthorized"', alternate)
        self.assertLess(alternate.index('"buyer_authority");'), alternate.index('const held = await'))
        self.assertLess(alternate.index('const held = await'), alternate.index('const res = await boundedFetch'))
        self.assertIn('if (uid) await cleanup(uid, accessToken);', alternate)
        with self.assertRaisesRegex(t.Denied, "PROBE_LITERAL_INVALID"):
            t.stage_probe("b"*24, "a"*64, 123456789, held_parser="true")

    def test_fixture_denial_not_classification(self):
        for state in ("ambiguous", "sign_in_gated"):
            self.assertTrue(t.classify_denial({"ok": True, "state": state, "allowOtp": False}))
            for invalid in (True, None, 0, "false"):
                self.assertFalse(t.classify_denial({"ok": True, "state": state, "allowOtp": invalid}))
            self.assertFalse(t.classify_denial({"ok": False, "state": state, "allowOtp": False}))
            self.assertFalse(t.classify_denial({"ok": True, "state": state}))
        for body in (None, [], {"ok": True, "state": "approved", "allowOtp": True},
                     {"ok": True, "state": "rejected", "allowOtp": False},
                     {"ok": True, "state": ["sign_in_gated"], "allowOtp": False}):
            self.assertFalse(t.classify_denial(body))

    def test_stale_only(self):
        row = {"line_id": "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
               "product_id": "a6182000-0000-4000-8000-000000000003", "quantity": 18}
        payload = t.cas_payload(row)
        self.assertEqual(payload["p_expected_quantity"], 19)
        self.assertEqual(payload["p_quantity"], 18)
        self.assertEqual(payload["p_product_id"], "a6182000-0000-4000-8000-000000000004")
        # Mirrors the pinned CAS condition: even if a concurrent writer makes
        # the quantity equal to the supplied expectation, product mismatch holds.
        for quantity in (18, 19, 24):
            self.assertTrue(row["product_id"] != payload["p_product_id"]
                            or quantity != payload["p_expected_quantity"])
        with self.assertRaisesRegex(t.Denied, "QA_CAS_TARGET_DRIFT"):
            t.cas_payload(dict(row, quantity=19))

    def test_publishable_only(self):
        with patch.dict(os.environ, {"QA_PUBLISHABLE_KEY": "sb_secret_bad"}):
            with self.assertRaisesRegex(t.Denied, "PUBLISHABLE_KEY_REQUIRED"):
                t.public_key()

    def test_all_six_base_checks_precede_scratch_lane(self):
        calls = []
        def fake_http(url, headers, data=None):
            calls.append((url, headers, data))
            if url.endswith("buyer-login-gateway"):
                return 200, {"ok": True, "state": "ambiguous", "allowOtp": False}
            if url.endswith("msg91-otp"):
                self.assertIsInstance(data["accessToken"], dict)
                return 401, {"error": "provider_verification_failed"}
            if url.endswith("/auth/v1/user") and headers.get("Authorization") == "Bearer invalid.qa.token":
                return 403, {"code": 403, "error_code": "bad_jwt"}
            return 401, {}
        with patch.object(t, "http", side_effect=fake_http), patch.object(t, "inventory"), patch.object(t, "full_probes", side_effect=lambda *_: self.assertEqual(len(calls), 6)) as full:
            t.probes({}, "sb_publishable_test")
            full.assert_called_once_with({}, "sb_publishable_test")
        self.assertEqual(len(calls), 6)
        self.assertTrue(all(c[0].startswith(t.BASE + "/") for c in calls))
        self.assertFalse(any("update_customer_order_draft" in c[0] for c in calls))

    def test_invalid_jwt_denial_contract_is_exact(self):
        cases = [(403, {"code": 403, "error_code": "bad_jwt"}, None),
                 (403, {}, "HTTP_ASSERTION_FAILED"),
                 (403, {"error_code": "not_admin"}, "HTTP_ASSERTION_FAILED"),
                 (403, {"error_code": "bad_jwt", "id": "unexpected-user"}, "HTTP_ASSERTION_FAILED"),
                 (401, {"error_code": "bad_jwt"}, "HTTP_ASSERTION_FAILED"),
                 (200, {"error_code": "bad_jwt"}, "HTTP_ASSERTION_FAILED"),
                 (429, {"error_code": "bad_jwt"}, "HTTP_ASSERTION_FAILED"),
                 (500, {"error_code": "bad_jwt"}, "HTTP_ASSERTION_FAILED")]
        for status, body, stop in cases:
            with self.subTest(status=status, body=body):
                def fake_http(url, headers, data=None):
                    if url.endswith("/auth/v1/user") and headers.get("Authorization"):
                        return status, body
                    if url.endswith("buyer-login-gateway"):
                        return 200, {"ok": True, "state": "ambiguous", "allowOtp": False}
                    if url.endswith("msg91-otp"):
                        return 401, {"error": "provider_verification_failed"}
                    return 401, {}
                with patch.object(t, "http", side_effect=fake_http), patch.object(t, "inventory"), patch.object(t, "full_probes") as full:
                    if stop:
                        with self.assertRaisesRegex(t.Denied, "^" + stop + "$"):
                            t.probes({}, "sb_publishable_test")
                        full.assert_not_called()
                    else:
                        t.probes({}, "sb_publishable_test")
                        full.assert_called_once()

    def test_workflows_are_separate_and_live_lock_shared(self):
        workflows = ROOT / ".github/workflows"
        offline = (workflows / "genie-qa-negative-http-ci.yml").read_text()
        live = (workflows / "genie-qa-negative-http.yml").read_text()
        self.assertIn("  pull_request:", offline)
        self.assertNotIn("environment:", offline)
        self.assertNotIn("secrets.", offline)
        self.assertNotIn("workflow_dispatch:", offline)
        self.assertIn("  workflow_dispatch:", live)
        self.assertNotIn("pull_request:", live)
        self.assertIn("environment: genie-qa-bootstrap", live)
        self.assertIn("group: genie-qa-msg91-edge-commission", live)
        self.assertIn("cancel-in-progress: false", live)

    def test_exact_main_no_process(self):
        head = "a" * 40
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / ".git").mkdir()
            (root / ".git/HEAD").write_text(head + "\n")
            with patch.object(t, "ROOT", root), patch.dict(os.environ, {"EXPECTED_SHA": head, "GH_TOKEN": "test"}), patch.object(t, "http", return_value=(200, {"ref": "refs/heads/main", "object": {"sha": head}})) as request:
                t.assert_exact_main()
                self.assertEqual(request.call_args.args[0], t.GITHUB_MAIN)
                request.return_value = (200, {"ref": "refs/heads/main", "object": {"sha": "b" * 40}})
                with self.assertRaisesRegex(t.Denied, "MAIN_MOVED"):
                    t.assert_exact_main()
                (root / ".git/HEAD").write_text("ref: refs/heads/main\n")
                with self.assertRaisesRegex(t.Denied, "CHECKOUT_MISMATCH"):
                    t.assert_exact_main()

    def test_census_exact_envelope(self):
        source = (ROOT / "scripts/genie-qa/forward_preservation.sql").read_text()
        self.assertEqual(t.census_select(), source.split("BEGIN READ ONLY;\n", 1)[1].rsplit("\nCOMMIT;\n", 1)[0])
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts/genie-qa").mkdir(parents=True)
            (root / "scripts/genie-qa/forward_preservation.sql").write_text(source.replace("BEGIN READ ONLY;", "BEGIN;"))
            with patch.object(t, "ROOT", root), self.assertRaisesRegex(t.Denied, "QA_CENSUS_ENVELOPE_CHANGED"):
                t.census_select()

    def test_database_driver_read_only_and_exact_text(self):
        conn = MagicMock()
        cursor = conn.cursor.return_value.__enter__.return_value
        cursor.fetchone.return_value = ("on",)
        cursor.description = [("value",)]
        cursor.fetchall.return_value = [('{"x": 1}',)]
        driver = types.ModuleType("psycopg2")
        driver.connect = MagicMock(return_value=conn)
        extensions = types.ModuleType("psycopg2.extensions")
        extensions.new_type = MagicMock()
        extensions.register_type = MagicMock()
        env = {"PGDATABASE": "postgresql://postgres:dummy@db.skhpmltfjgqitntkmclb.supabase.co:5432/postgres",
               "PGSSLROOTCERT": "/tmp/qa-ca.pem"}
        with patch.dict(sys.modules, {"psycopg2": driver, "psycopg2.extensions": extensions}), patch.dict(os.environ, {}, clear=True):
            result = t.db("SELECT 1", env)
            self.assertEqual(result, b'{"x": 1}\n')
            self.assertEqual(hashlib.sha256(result).hexdigest(), hashlib.sha256(b'{"x": 1}\n').hexdigest())
            driver.connect.assert_called_once_with(env["PGDATABASE"], sslmode="verify-full", sslrootcert=env["PGSSLROOTCERT"], connect_timeout=10, client_encoding="UTF8", options="-c default_transaction_read_only=on -c statement_timeout=15000")
            conn.set_session.assert_called_once_with(readonly=True, autocommit=False)
            cursor.execute.assert_any_call("SHOW transaction_read_only")
            conn.rollback.assert_called_once()
            conn.close.assert_called_once()
            cursor.fetchone.return_value = ("off",)
            with self.assertRaisesRegex(t.Denied, "QA_DATABASE_NOT_READ_ONLY"):
                t.db("SELECT 1", env)
            with patch.dict(os.environ, {"PGHOST": "untrusted"}):
                with self.assertRaisesRegex(t.Denied, "AMBIENT_LIBPQ_ENV_DENIED"):
                    t.db("SELECT 1", env)


    def test_stage_pinned_source_and_expiring_capability(self):
        proof = "a" * 64
        run_id = "b" * 24
        files = t.stage_probe(run_id, proof, 123456789)
        src = files["index.ts"]
        self.assertNotIn(proof, src)
        self.assertIn(hashlib.sha256(proof.encode()).hexdigest(), src)
        self.assertIn("const RUN = \"" + run_id + "\"", src)
        self.assertIn("const EXPIRY = 123456789", src)
        self.assertIn("async function classifyMobile(", src)
        self.assertNotIn("async function classifyEmail(", src)
        self.assertNotIn('lookupError.message', src)
        self.assertIn("auth.admin.createUser", src)
        self.assertIn("auth.signInWithPassword", src)
        self.assertIn("auth.admin.deleteUser", src)
        self.assertIn("body?.code === \"PT409\"", src)
        self.assertIn("Deno.env.get(\"QA_MSG91_PROVIDER_ENABLED\") === undefined", src)
        self.assertNotIn('sendOtp', src)
        self.assertNotIn('signInWithOtp', src)
        self.assertNotIn('get_customer_order_draft_v1"', src)
        self.assertNotIn("auth.audit_log_entries", src)
        with self.assertRaisesRegex(t.Denied, "PROBE_LITERAL_INVALID"):
            t.stage_probe("../bad", proof, 123)

    def test_management_writes_only_unique_scratch_paths(self):
        for method, path in (("DELETE","functions/msg91-otp"), ("POST","secrets"),
                            ("PATCH","functions/genie-qa-negative-"+"b"*24),
                            ("POST","functions/deploy?slug=buyer-login-gateway")):
            with patch.object(t,"http") as request:
                with self.assertRaisesRegex(t.Denied,"MANAGEMENT_MUTATION_DENIED"):
                    t.management_mutation(method,path)
                request.assert_not_called()

    def test_scratch_cleanup_is_run_scoped(self):
        run_id = "a"*24
        fixture = {"id":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee","email":"genie-qa-transport-"+run_id+"@example.invalid","run":run_id}
        call = MagicMock(return_value=(200,{"ok":True,"cleanup_complete":True}))
        with patch.object(t,"db",side_effect=[__import__("json").dumps([fixture]).encode(), b"[]"]):
            t.recover_fixture({},call,run_id)
            call.assert_called_once_with({"action":"cleanup","uid":fixture["id"]})
        call.reset_mock()
        with patch.object(t,"db",return_value=__import__("json").dumps([dict(fixture,run="wrong")]).encode()):
            with self.assertRaisesRegex(t.Denied,"SCRATCH_IDENTITY_SCOPE_DENIED"):
                t.recover_fixture({},call,run_id)
            call.assert_not_called()

    def test_scratch_success_and_fail_closed_cleanup(self):
        slug = "genie-qa-negative-" + "b"*24
        base = {k:{} for k in t.BUNDLES}
        meta = {"slug":slug,"name":slug,"id":"synthetic-id","verify_jwt":False,"version":1,"status":"ACTIVE","ezbr_sha256":"c"*64}
        read_only_failures = {
            "rejected": [("rejected", 500, {}, "FIXTURE_CLASSIFICATION_FAILED:rejected")],
            "staff": [("staff", 500, {}, "FIXTURE_CLASSIFICATION_FAILED:staff")],
            "rejected_transport": [("rejected", None, None, "HTTP_TRANSPORT_FAILED")],
            "multiple_read_only": [("rejected", 500, {}, "FIXTURE_CLASSIFICATION_FAILED:rejected"),
                                   ("staff", None, None, "HTTP_TRANSPORT_FAILED"),
                                   ("provider", 500, {}, "REAL_PROVIDER_DENIAL_NOT_PROVEN")],
            "provider": [("provider", 500, {}, "REAL_PROVIDER_DENIAL_NOT_PROVEN")],
        }
        for failure in ("none", *read_only_failures, "cleanup", "digest", "compile_digest", "source_drift", "lost_pt409", "pt409_500", "pt409_bad_body"):
            deployed = False
            deleted = False
            attempted = []
            authorized_actions = []
            injected = {action: (status, body) for action, status, body, _ in read_only_failures.get(failure, [])}
            def mutate(method,path,raw=None,content_type=None):
                nonlocal deployed, deleted
                attempted.append((method,path))
                if method=="DELETE":
                    deleted=True
                    deployed=False
                    return 200, {}
                if "bundleOnly=true" not in path:
                    deployed=True
                return 201,dict(meta,ezbr_sha256="d"*64) if ((failure == "digest" and "bundleOnly=true" not in path) or (failure == "compile_digest" and "bundleOnly=true" in path)) else meta
            def inv():
                return dict(base,**({slug:meta} if deployed else {}))
            def request(url,headers,data=None,**kwargs):
                if "x-genie-qa-proof" not in headers:
                    return 403,{"ok":False,"error":"scope_denied"}
                action=data["action"]
                authorized_actions.append(action)
                if action in injected:
                    status, body = injected[action]
                    if status is None:
                        raise t.Denied("HTTP_TRANSPORT_FAILED")
                    return status, body
                if action=="rejected":
                    return 200,{"ok":True,"state":"rejected","allowOtp":False}
                if action=="staff":
                    return 200,{"ok":True,"state":"employee","allowOtp":False}
                if action=="provider":
                    return (401,{"ok":False,"error":"provider_verification_failed","provider_reached":True,"provider_invalid_token":True,"upstream_status":200})
                if action=="pt409":
                    if failure == "lost_pt409":
                        raise t.Denied("HTTP_TRANSPORT_FAILED")
                    if failure == "pt409_500":
                        return 500, {"ok":False,"error":"probe_failed"}
                    if failure == "pt409_bad_body":
                        return 409, {"ok":False,"code":"PT409","upstream_status":409,"synthetic_session":True,"cleanup_complete":False}
                    return 409,{"ok":False,"code":"PT409","upstream_status":409,"synthetic_session":True,"cleanup_complete":True}
                self.fail("unexpected action")
            with patch.object(t,"scope"), patch.object(t,"snapshot",return_value=t.BASELINE), patch.object(t,"inventory"), patch.object(t,"assert_exact_main"), patch.object(t,"function_inventory",side_effect=inv), patch.object(t,"management",return_value=meta), patch.object(t,"management_mutation",side_effect=mutate), patch.object(t,"verify_deployed_source",side_effect=t.Denied("SCRATCH_SOURCE_BYTES_DRIFT:index.ts") if failure == "source_drift" else None) as source_check, patch.object(t,"recover_fixture", side_effect=t.Denied("SCRATCH_IDENTITY_CLEANUP_FAILED") if failure == "cleanup" else None) as recover, patch.object(t,"fixture_rows",return_value=[]) as absence, patch.object(t,"http",side_effect=request), patch.object(t,"report_probe_failure",wraps=t.report_probe_failure) as report, patch.object(t.secrets,"token_hex",side_effect=lambda n: "b"*24 if n==12 else "a"*(n*2)):
                if failure in ("none","compile_digest"):
                    t.full_probes({}, "sb_publishable_test")
                elif failure in read_only_failures:
                    with self.assertRaises(t.Denied) as denied:
                        t.full_probes({}, "sb_publishable_test")
                    self.assertEqual(str(denied.exception), ";".join(reason for _, _, _, reason in read_only_failures[failure]))
                    self.assertEqual(authorized_actions, ["rejected", "staff", "provider"])
                    self.assertEqual([entry.args for entry in report.call_args_list],
                                     [(action, status, body) for action, status, body, _ in read_only_failures[failure]])
                else:
                    reason = {
                              "cleanup":"SCRATCH_IDENTITY_CLEANUP_FAILED",
                              "digest":"SCRATCH_DEPLOY_HASH_DRIFT",
                              "source_drift":"SCRATCH_SOURCE_BYTES_DRIFT:index.ts",
                              "lost_pt409":"SCRATCH_REQUEST_OUTCOME_UNKNOWN",
                              "pt409_500":"SCRATCH_REQUEST_OUTCOME_UNKNOWN",
                              "pt409_bad_body":"SCRATCH_REQUEST_OUTCOME_UNKNOWN"}[failure]
                    with self.assertRaisesRegex(t.Denied, reason):
                        t.full_probes({}, "sb_publishable_test")
                recover.assert_called_once()
                if failure == "digest":
                    source_check.assert_not_called()
                else:
                    source_check.assert_called_once()
                if failure in ("cleanup","lost_pt409","pt409_500","pt409_bad_body"):
                    self.assertFalse(deleted)
                    self.assertTrue(deployed)
                    absence.assert_not_called()
                else:
                    absence.assert_called_once()
                    self.assertTrue(deleted)
                    self.assertFalse(deployed)
                    self.assertEqual(attempted[-1],("DELETE","functions/"+slug))

    def test_cleanup_retries_until_database_absence(self):
        run_id = "a"*24
        fixture = {"id":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee","email":"genie-qa-transport-"+run_id+"@example.invalid","run":run_id}
        call = MagicMock(side_effect=[t.Denied("HTTP_TRANSPORT_FAILED"), (200,{"ok":True,"cleanup_complete":True})])
        with patch.object(t,"fixture_rows",side_effect=[[fixture],[fixture],[fixture],[]]), patch.object(t.time,"sleep"):
            t.recover_fixture({},call,run_id)
        self.assertEqual(call.call_count,2)
        call = MagicMock(return_value=(200,{"ok":True,"cleanup_complete":True}))
        with patch.object(t,"fixture_rows",return_value=[fixture]), patch.object(t.time,"sleep"):
            with self.assertRaisesRegex(t.Denied,"SCRATCH_IDENTITY_CLEANUP_FAILED"):
                t.recover_fixture({},call,run_id)
        self.assertEqual(call.call_count,3)

    def test_compile_metadata_optional_but_live_readback_strict(self):
        slug = "genie-qa-negative-"+"a"*24
        base = {"slug":slug,"name":slug,"id":"scratch-id","status":"ACTIVE","version":1}
        live = dict(base, verify_jwt=False, ezbr_sha256="a"*64)
        self.assertIsNone(t.scratch_meta(base,slug))
        self.assertEqual(t.verify_scratch_readback(base,base,live,slug),"a"*64)
        for bad in (dict(base,verify_jwt=True),dict(base,ezbr_sha256="bad"),dict(base,slug="wrong")):
            with self.assertRaises(t.Denied):
                t.scratch_meta(bad,slug)
        for bad in (base,dict(live,verify_jwt=True),dict(live,id="other"),dict(live,version=2)):
            with self.assertRaises(t.Denied):
                t.verify_scratch_readback(base,base,bad,slug)
        self.assertEqual(t.verify_scratch_readback(dict(base,ezbr_sha256="b"*64),base,live,slug),"a"*64)
        with self.assertRaisesRegex(t.Denied,"SCRATCH_DEPLOY_HASH_DRIFT"):
            t.verify_scratch_readback(base,dict(base,ezbr_sha256="b"*64),live,slug)
        for bad, reason in ((dict(live,status="INACTIVE"),"SCRATCH_LIVE_STATUS_DRIFT"),
                            (dict(live,version=2),"SCRATCH_LIVE_VERSION_DRIFT")):
            with self.assertRaisesRegex(t.Denied,reason):
                t.verify_scratch_readback(base,base,bad,slug)

    def test_source_readback_exact_bytes_and_paths(self):
        files = {"index.ts":"export const x = 1;\n","provider-verify.mjs":"export const y = 2;\n"}
        entry = "/tmp/user_fn_skhpmltfjgqitntkmclb_aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee_23/source/index.ts"
        actual = {"entrypoint_path":"file://" + entry, "slug":"genie-qa-negative-"+"b"*24, "id":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"}
        def body(parts):
            data = []
            for name, content in parts:
                data.append(b"--test\r\nContent-Disposition: form-data; name=\"file\"\r\nSupabase-Path: " +
                            name.encode() + b"\r\nContent-Type: application/octet-stream\r\n\r\n" +
                            content.encode() + b"\r\n")
            return b"".join(data) + b"--test--\r\n"
        ct = "multipart/form-data; boundary=test"
        valid = [(entry, files["index.ts"]),("/tmp/user_fn_skhpmltfjgqitntkmclb_aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee_23/source/provider-verify.mjs",files["provider-verify.mjs"])]
        t.verify_source_parts(ct,body(valid),actual,files)
        t.verify_source_parts(ct,body(list(files.items())),actual,files)
        slug = actual["slug"]
        hosted = "/tmp/user_fn_" + t.REF + "_" + actual["id"] + "_23/source"
        # CLI server-unbundle fixtures use source/index.ts; the QA connector
        # returns slug/index.ts. Cover every explicitly supported namespace.
        for root in ("source", "src", "/src", slug, "supabase/functions/"+slug,
                     "source/"+slug, "source/supabase/functions/"+slug,
                     hosted, hosted+"/"+slug, hosted+"/functions/"+slug,
                     hosted+"/supabase/functions/"+slug, hosted.replace("_23/source", "_999/source")):
            with self.subTest(root=root):
                t.verify_source_parts(ct,body([(root+"/"+n,v) for n,v in files.items()]),actual,files)
        for parts, reason in (
            ([("source/index.ts",files["index.ts"]),(slug+"/provider-verify.mjs",files["provider-verify.mjs"])],"SCRATCH_SOURCE_ROOT_MISMATCH"),
            ([("/tmp/user_fn_tcxvcatsqqertcnycuop_"+actual["id"]+"_23/source/"+n,v) for n,v in files.items()],"SCRATCH_SOURCE_PATH_DRIFT"),
            ([("/tmp/user_fn_"+t.REF+"_bbbbbbbb-bbbb-cccc-dddd-eeeeeeeeeeee_23/source/"+n,v) for n,v in files.items()],"SCRATCH_SOURCE_PATH_DRIFT"),
            ([(hosted.replace("user_fn_", "other_fn_")+"/"+n,v) for n,v in files.items()],"SCRATCH_SOURCE_PATH_DRIFT"),
            ([(hosted.replace("_23/source", "_x/source")+"/"+n,v) for n,v in files.items()],"SCRATCH_SOURCE_PATH_DRIFT"),
            ([(hosted.replace("/source", "/other")+"/"+n,v) for n,v in files.items()],"SCRATCH_SOURCE_PATH_DRIFT"),
            ([(hosted+"/extra/"+slug+"/"+n,v) for n,v in files.items()],"SCRATCH_SOURCE_PATH_DRIFT"),
            ([(hosted.replace("/tmp/", "/var/")+"/"+n,v) for n,v in files.items()],"SCRATCH_SOURCE_PATH_DRIFT"),
            ([valid[0]],"SCRATCH_SOURCE_FILESET_DRIFT"),
            (valid + [valid[0]],"SCRATCH_SOURCE_FILESET_DRIFT"),
            (valid + [("/tmp/user_fn_skhpmltfjgqitntkmclb_aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee_23/source/extra.ts","extra")],"SCRATCH_SOURCE_FILESET_DRIFT"),
            ([(entry,"changed"),valid[1]],"SCRATCH_SOURCE_BYTES_DRIFT:index.ts"),
            ([("/other/index.ts",files["index.ts"]),valid[1]],"SCRATCH_SOURCE_PATH_DRIFT"),
            ([("../index.ts",files["index.ts"]),valid[1]],"SCRATCH_SOURCE_PATH_INVALID"),
        ):
            with self.subTest(reason=reason):
                with self.assertRaisesRegex(t.Denied,reason):
                    t.verify_source_parts(ct,body(parts),actual,files)
        for bad_root in ("/tmp/user_fn_tcxvcatsqqertcnycuop_"+actual["id"]+"_23/source",
                         "/tmp/user_fn_"+t.REF+"_bbbbbbbb-bbbb-cccc-dddd-eeeeeeeeeeee_23/source",
                         "/arbitrary/source"):
            with self.subTest(metadata_root=bad_root):
                bad_actual = {**actual, "entrypoint_path": "file://" + bad_root + "/index.ts"}
                with self.assertRaisesRegex(t.Denied,"SCRATCH_ENTRYPOINT_DRIFT"):
                    t.verify_source_parts(ct,body([(bad_root+"/"+n,v) for n,v in files.items()]),bad_actual,files)
        with self.assertRaisesRegex(t.Denied,"SCRATCH_SOURCE_MULTIPART_INVALID"):
            t.verify_source_parts("application/json",b"{}",actual,files)

    def test_source_readback_rejects_transfer_decoding_defects(self):
        files = {"index.ts":"export const x = 1;\n","provider-verify.mjs":"export const y = 2;\n"}
        actual = {"entrypoint_path":"file:///tmp/user_fn_skhpmltfjgqitntkmclb_aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee_23/source/index.ts", "slug":"genie-qa-negative-"+"b"*24, "id":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"}
        ct = "multipart/form-data; boundary=test"
        def part(disposition, content, malformed=False):
            encoded = base64.b64encode(content)
            if malformed:
                # Python's decoder recovers the original bytes but records
                # InvalidBase64CharactersDefect only after payload decoding.
                encoded = encoded[:4] + b"!" + encoded[4:]
            return (b"--test\r\nContent-Disposition: " + disposition +
                    b"\r\nContent-Transfer-Encoding: base64\r\n\r\n" + encoded + b"\r\n")
        first = b'form-data; name="file"; filename="index.ts"'
        second = b'form-data; name="file"; filename="provider-verify.mjs"'
        meta = b'form-data; name="metadata"'
        metadata = b'{"entrypoint_path":"index.ts","deno2_entrypoint_path":"source/index.ts"}'
        good_first = part(first, files["index.ts"].encode())
        good_second = part(second, files["provider-verify.mjs"].encode())
        good_meta = part(meta, metadata)
        end = b"--test--\r\n"
        t.verify_source_parts(ct, good_meta + good_first + good_second + end, actual, files)
        for malformed in (
            good_meta + part(first, files["index.ts"].encode(), True) + good_second,
            good_meta + good_first + part(second, files["provider-verify.mjs"].encode(), True),
            part(meta, metadata, True) + good_first + good_second,
        ):
            with self.assertRaisesRegex(t.Denied, "SCRATCH_SOURCE_PART_INVALID"):
                t.verify_source_parts(ct, malformed + end, actual, files)

    def test_probe_diagnostics_do_not_echo_untrusted_values(self):
        with patch("builtins.print") as printer:
            t.report_probe_failure("pt409",500,{"stage":"auth_signin","raw":"secret"})
            printer.assert_called_once_with("SCRATCH_PROBE_FAILURE:pt409:HTTP_500:auth_signin",flush=True)
            printer.reset_mock()
            t.report_probe_failure("provider",500,{"stage":"secret","raw":"secret"})
            printer.assert_called_once_with("SCRATCH_PROBE_FAILURE:provider:HTTP_500:unclassified",flush=True)
            printer.reset_mock()
            t.report_probe_failure("provider","secret",{"stage":[]})
            printer.assert_called_once_with("SCRATCH_PROBE_FAILURE:provider:HTTP_unknown:unclassified",flush=True)

    def test_scratch_password_respects_gotrue_limit(self):
        src = t.stage_probe("b"*24,"a"*64,123456789)["index.ts"]
        self.assertIn('const password = crypto.randomUUID().replaceAll("-", "") +\n'
                      '      crypto.randomUUID().replaceAll("-", "") + "aA1!";', src)
        self.assertIn('check(password.length === 68, "auth_create");', src)
        self.assertLess(src.index('check(password.length === 68'), src.index('auth.admin.createUser'))
        self.assertNotIn('crypto.randomUUID() + crypto.randomUUID()', src)
        sample = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        password = sample.replace("-", "") * 2 + "aA1!"
        self.assertEqual(len(password.encode("ascii")), 68)
        self.assertLessEqual(len(password.encode("ascii")), 72)

    def test_expiry_guards_and_recovery_only_window(self):
        src = t.stage_probe("b"*24,"a"*64,123456789)["index.ts"]
        self.assertIn("const CLEANUP_EXPIRY = EXPIRY + 8 * 60 * 1000",src)
        self.assertIn("Date.now() >= CLEANUP_EXPIRY",src)
        self.assertLess(src.index('if (action === "cleanup")'),src.index('if (!isolated() || Date.now() >= EXPIRY)'))
        for call in ("const created = await admin!.auth.admin.createUser","const profile = await admin!.from(\"profiles\").insert","const signed = await client.auth.signInWithPassword"):
            self.assertIn("check(isolated() && Date.now() < EXPIRY);\n    "+call,src)

    def test_source_pin_uses_sha256_and_rejects_changed_bytes(self):
        original = b"exact canonical source\n"
        with tempfile.TemporaryDirectory() as tmp:
            file = Path(tmp) / "source"
            file.write_bytes(original)
            with patch.object(t, "ROOT", Path(tmp)):
                self.assertEqual(t.pinned_source("source", hashlib.sha256(original).hexdigest()), original.decode())
                file.write_bytes(original + b"x")
                with self.assertRaisesRegex(t.Denied, "CANONICAL_PROBE_SOURCE_DRIFT"):
                    t.pinned_source("source", hashlib.sha256(original).hexdigest())

    def test_scratch_outbound_destinations_are_pinned(self):
        src = t.stage_probe("b"*24,"a"*64,123456789)["index.ts"]
        self.assertIn('if (input instanceof Request) throw Error("QA_HTTP_REQUEST_DENIED")', src)
        self.assertIn("candidate.origin !== QA_URL", src)
        self.assertIn("candidate.username || candidate.password || candidate.hash", src)
        self.assertIn("const approvedPaths = adminUser ? [...fixedPaths, path] : fixedPaths", src)
        self.assertIn("const target = new URL(QA_URL)", src)
        self.assertIn("target.pathname = approvedPath", src)
        self.assertIn("target.search = candidate.search", src)
        self.assertIn("const url = candidate.href", src)
        self.assertIn('if (allowedUrls.includes(url)) {\n    return fetch(url, { ...init, redirect: "error"', src)
        self.assertIn('...init, redirect: "error", signal: AbortSignal.timeout(10000)', src)
        self.assertIn('fetch("https://api.msg91.com/api/v5/widget/verifyAccessToken", {', src)
        self.assertNotIn("fetch(input,", src)
        self.assertNotIn("boundedFetch(url, init)", src)

    def test_live_gate_not_available_on_pr(self):
        with patch.dict(os.environ, {"GITHUB_EVENT_NAME": "pull_request"}):
            with self.assertRaisesRegex(t.Denied, "WORKFLOW_SCOPE_DENIED"):
                t.main()

if __name__ == "__main__":
    unittest.main()
