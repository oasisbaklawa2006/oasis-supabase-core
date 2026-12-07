"""Source candidate: isolated, protected one-shot v2 smoke lifecycle.

No canonical migrations, no production endpoints, no credential output or
session reuse. A spent or ambiguously seeded ledger is never reset or deleted.
The protected workflow must supply an independently reviewed, expiring window.
"""
import base64
import datetime as dt
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import secrets
import signal
import tempfile
import uuid

import negative_http_transport as neg
import parser_authenticated_smoke as smoke
import parser_budget_upgrade as budget
import parser_release_inventory as inv
import parser_smoke_state as state
import parser_smoke_transport as transport
import parser_function_versions as versions
import parser_followup_contract as followup
import parser_followup_catalog as followup_catalog
import parser_final_smoke as final_smoke
from verify_qa_target import validate_target

AUTH = "AUTHORIZE-GENIE-QA-SIX-SLOT-PAID-SMOKE"
RECOVERY = "AUTHORIZE-GENIE-QA-SMOKE-CLEANUP"
WORKFLOW = "oasisbaklawa2006/oasis-supabase-core/.github/workflows/genie-qa-parser-smoke.yml@refs/heads/main"
PIN = versions.PIN
COMPANIES = ("a6150000-0000-4000-8000-000000000001", "a6150000-0000-4000-8000-000000000002", None)
DRAFTS = ("97cbf42e-9446-4c61-ba42-8d80cbd5bf64", "06815873-f559-4fae-b77b-79ed5434d37d")
SLOTS = ("a", "b", "denied")
FINALIZE_MARGIN = 600
# Commit-to-transport handoff budget, derived from the transport's own gate so
# the two cannot drift apart. The transport step (parser_smoke_transport) needs
# PROBE_MIN_SECONDS + DEADLINE_RESERVE remaining when it reads the handoff.
# HANDOFF_DELAY_BUDGET bounds everything between the pre-commit deadline check
# and that read: the commit itself and the step transition. Slower than this
# fails closed in the transport; the committed one-shot ledger is never reset.
HANDOFF_DELAY_BUDGET = 120
HANDOFF_MARGIN = (transport.PROBE_MIN_SECONDS + transport.DEADLINE_RESERVE
                  + HANDOFF_DELAY_BUDGET)
# Worst-case pre-commit work: ledger staging, review and main re-verification,
# secret activation and inventory readback (each call has its own timeout).
SETUP_BUDGET = 130
PRESEED_MARGIN = HANDOFF_MARGIN + SETUP_BUDGET
NAMES = ("GENIE_QA_PARSER_ACCESS", "GENIE_QA_SMOKE_RUN_ID")
UUID = r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}"
MARKERS = """SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'email',email,
'run',raw_app_meta_data->>'genie_qa_smoke_run','slot',raw_app_meta_data->>'genie_qa_smoke_slot')),'[]'::jsonb)
FROM auth.users WHERE email LIKE 'genie-qa-smoke-%@example.invalid'
OR raw_app_meta_data ? 'genie_qa_smoke_run' OR raw_app_meta_data ? 'genie_qa_smoke_slot'"""
LEDGER = """SELECT coalesce(jsonb_agg(to_jsonb(w)),'[]'::jsonb)
FROM genie_qa_parser_budget.run_window w"""
require = neg.require
Denied = neg.Denied


def now():
    return dt.datetime.now(dt.timezone.utc)


def utc(value):
    require(isinstance(value, str) and re.fullmatch(
        r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z", value), "QA_SMOKE_EXPIRY_INVALID")
    try:
        return dt.datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc)
    except ValueError:
        raise Denied("QA_SMOKE_EXPIRY_INVALID") from None


def context(env, *, live_main=True):
    v17_cleanup = (final_smoke.v17(env) or final_smoke.five(env)) and env.get("QA_AUTHORIZATION") == RECOVERY
    require(env.get("GITHUB_ACTIONS") == "true" and
            env.get("GITHUB_EVENT_NAME") == "workflow_dispatch" and
            env.get("GITHUB_REPOSITORY") == "oasisbaklawa2006/oasis-supabase-core" and
            env.get("GITHUB_REF") == "refs/heads/main" and
            env.get("GITHUB_WORKFLOW_REF") == WORKFLOW and
            env.get("GITHUB_WORKFLOW_SHA") == env.get("EXPECTED_SHA") == env.get("GITHUB_SHA") and
            re.fullmatch(r"[0-9a-f]{40}", env.get("EXPECTED_SHA", "")) and
            (v17_cleanup or env.get("QA_APPROVED_PARSER_BUNDLE") ==
             (final_smoke.pin(env) if final_smoke.selected(env) else PIN)),
            "QA_SMOKE_SCOPE_DENIED")
    require(env.get("QA_AUTHORIZATION") in (AUTH, followup.AUTH, final_smoke.FIVE_AUTH, RECOVERY), "QA_SMOKE_AUTHORIZATION_REQUIRED")
    if final_smoke.selected(env):
        require(env.get("GITHUB_RUN_ATTEMPT") == "1" and env["QA_AUTHORIZATION"] in
                (final_smoke.FIVE_AUTH if final_smoke.five(env) else AUTH, RECOVERY),
                "QA_FINAL_SMOKE_ONCE_OR_RECOVERY_REQUIRED")
    require(env["QA_AUTHORIZATION"] != final_smoke.FIVE_AUTH or final_smoke.five(env),
            "QA_FIVE_SLOT_FIXED_RUN_REQUIRED")
    if v17_cleanup:
        require(not env.get("QA_NEGATIVE_RUN") and not env.get("QA_REPLACEMENT_DEPLOYMENT_RUN"),
                "QA_V17_RECOVERY_PAID_INPUT_DENIED")
    elif final_smoke.five(env):
        require(env.get("QA_REPLACEMENT_DEPLOYMENT_RUN") == final_smoke.replacement.V19_DEPLOYMENT_RUN,
                "QA_FIVE_SLOT_DEPLOYMENT_BINDING_INVALID")
    elif final_smoke.v17(env):
        require(re.fullmatch(r"06a7ce0c-6c54-4198-a915-021d63549a2f:17:[0-9a-f]{64}", final_smoke.pin(env))
                and re.fullmatch(r"[1-9][0-9]*", env.get("QA_REPLACEMENT_DEPLOYMENT_RUN", "")),
                "QA_V17_SMOKE_BINDING_INVALID")
    validate_target(env.get("QA_DATABASE_URL", ""), mode="apply")
    if live_main:
        neg.assert_exact_main()
    else:
        # Cleanup must still run if main moved after provisioning. It may use
        # only the original exact checkout and its own verified run markers.
        require((neg.ROOT / ".git/HEAD").read_text().strip() == env["EXPECTED_SHA"],
                "CHECKOUT_MISMATCH")


def review(env, minimum):
    # Independent approval is real human evidence, not a provider-side API check.
    comment = budget.read_github_comment(env, env.get("QA_SMOKE_REVIEW_COMMENT", ""))
    require(comment.get("user", {}).get("login") == env.get("QA_WINDOW_APPROVER") ==
            "dineshmutrejabackup-cmd" and comment.get("created_at") == comment.get("updated_at"),
            "QA_SMOKE_REVIEW_INVALID")
    body = comment.get("body")
    require(isinstance(body, str), "QA_SMOKE_REVIEW_INVALID")
    lines = body.splitlines()
    required = ("QA-PARSER-EXCLUSIVE-WINDOW", "MAIN-MERGE-FREEZE",
                "QA-GENIE-SMOKE-CLEANUP-APPROVED" if env["QA_AUTHORIZATION"] == RECOVERY else
                "QA-GENIE-FIVE-SLOT-SMOKE-APPROVED" if final_smoke.five(env) else
                "QA-GENIE-SIX-SLOT-SMOKE-APPROVED",
                "release_sha=" + env["EXPECTED_SHA"],
                "run_id=" + env["QA_SMOKE_RUN_ID"])
    if final_smoke.v17(env) and env["QA_AUTHORIZATION"] != RECOVERY:
        required += ("QA-GENIE-V17-FINAL-SIX-SLOT-APPROVED",
                     "deployment_run="+env["QA_REPLACEMENT_DEPLOYMENT_RUN"],
                     "bundle_sha256="+final_smoke.bundle(env),
                     "negative_run="+env["QA_NEGATIVE_RUN"])
    if env["QA_AUTHORIZATION"] in (AUTH, followup.AUTH, final_smoke.FIVE_AUTH):
        if not final_smoke.v17(env):
            required += ("negative_run=" + env["QA_NEGATIVE_RUN"],)
        required += ("fixture_run=" + env["QA_FIXTURE_RUN"],
                     "fixture_artifact=" + env["QA_FIXTURE_ARTIFACT"],
                     "manifest_sha256=" + env["QA_APPROVED_MANIFEST_SHA256"],
                     "gemini_only=true", "synthetic_only=true", "provider_retention_reviewed=true")
        if final_smoke.selected(env):
            if final_smoke.five(env):
                required += ("deployment_run=" + final_smoke.replacement.V19_DEPLOYMENT_RUN,
                             "bundle_sha256=" + final_smoke.bundle(env))
            elif not final_smoke.v17(env):
                required += ("QA-GENIE-V12-FINAL-SIX-SLOT-APPROVED",
                             "deployment_run=" + final_smoke.DEPLOYMENT_RUN,
                             "bundle_sha256=" + final_smoke.BUNDLE)
            required += ("provider_project=gen-lang-client-0476206640",
                         "billing_mode=free-tier-billing-disabled", "provider_cap_inr=0")
        else:
            required += ("provider_cap_inr=100",)
        if env["QA_AUTHORIZATION"] == followup.AUTH:
            required += ("QA-GENIE-ONE-FOLLOWUP-SMOKE-APPROVED",
                         "legacy_run=" + followup.LEGACY_RUN, "legacy_sha256=" + followup.LEGACY_SHA)
    require(all(lines.count(line) == 1 for line in required), "QA_SMOKE_REVIEW_BINDING_INVALID")
    for line in required:
        if "=" in line:
            require([item for item in lines if item.startswith(line.split("=", 1)[0] + "=")] ==
                    [line], "QA_SMOKE_REVIEW_AMBIGUOUS")
    expiries = [line[11:] for line in lines if line.startswith("expires_at=")]
    require(len(expiries) == 1, "QA_SMOKE_EXPIRY_INVALID")
    expiry = utc(expiries[0])
    created = dt.datetime.fromisoformat(comment["created_at"].replace("Z", "+00:00"))
    current = now()
    require(created <= current < expiry and expiry-created <= dt.timedelta(hours=1)
            and (expiry-current).total_seconds() >= minimum, "QA_SMOKE_REVIEW_EXPIRED")
    return expiry


def run_id(env):
    value = env.get("QA_SMOKE_RUN_ID", "")
    require(re.fullmatch(UUID, value) and str(uuid.UUID(value)) == value,
            "QA_SMOKE_RUN_ID_INVALID")
    require(env.get("QA_AUTHORIZATION") != followup.AUTH or value == followup.FOLLOWUP_RUN,
            "QA_FOLLOWUP_FIXED_RUN_REQUIRED")
    require(value != followup.FOLLOWUP_RUN or env.get("QA_AUTHORIZATION") in (followup.AUTH, RECOVERY),
            "QA_FOLLOWUP_EXPLICIT_AUTHORIZATION_REQUIRED")
    return value


def email_for(run, slot):
    require(re.fullmatch(UUID, run) and slot in SLOTS, "QA_SMOKE_IDENTITY_SCOPE")
    return "genie-qa-smoke-" + run + "-" + slot + "@example.invalid"


def service_key(env):
    # A separately supplied QA-only legacy service-role JWT. Never send it to
    # the provider or the child smoke runner. Its claims are a scope sanity
    # check, not a replacement for server-side signature validation.
    key = env.get("QA_SMOKE_SERVICE_ROLE_JWT", "")
    require(re.fullmatch(r"[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+", key),
            "QA_SMOKE_SERVICE_KEY_REQUIRED")
    raw = key.split(".")[1]
    claims = json.loads(base64.urlsafe_b64decode(raw + "=" * (-len(raw) % 4)))
    require(claims.get("ref") == neg.REF and claims.get("role") == "service_role"
            and type(claims.get("exp")) is int and claims["exp"] > now().timestamp(),
            "QA_SMOKE_SERVICE_KEY_SCOPE")
    return key


def markers(db_env, run):
    rows = json.loads(neg.db(MARKERS, db_env))
    require(isinstance(rows, list) and len(rows) <= 3, "QA_SMOKE_IDENTITY_AMBIGUOUS")
    seen = set()
    for row in rows:
        require(isinstance(row, dict) and row.get("run") == run and row.get("slot") in SLOTS
                and row["slot"] not in seen and row.get("email") == email_for(run, row["slot"])
                and re.fullmatch(UUID, row.get("id", "")), "QA_SMOKE_IDENTITY_SCOPE")
        seen.add(row["slot"])
    return rows


def ledger(db_env):
    if final_smoke.selected(os.environ):
        return final_smoke.ledger(db_env)
    query = followup.LEDGER if os.environ.get("QA_SMOKE_RUN_ID") == followup.FOLLOWUP_RUN else LEDGER
    rows = json.loads(neg.db(query, db_env))
    require(isinstance(rows, list) and len(rows) <= 1, "QA_SMOKE_LEDGER_AMBIGUOUS")
    return rows


def secrets_map():
    rows = neg.management("secrets")
    inv.validate_secret_names(rows)
    result = {row["name"]: row.get("value") for row in rows}
    require(all(isinstance(value, str) and re.fullmatch(r"[0-9a-f]{64}", value)
                for value in result.values()), "QA_SMOKE_SECRET_INVENTORY_INVALID")
    return result


def recycle_count():
    private = state.directory(os.environ)
    if not private.exists():
        return 0
    state.validate_directory(private)
    present = {}
    for name, operation in (("version-post-attempt.json", "POST-ATTEMPT"),
                            ("version-post.json", "POST"), ("version-delete.json", "DELETE")):
        if (private / name).exists():
            row = state.read(private, name)
            require(row == {"run_id": os.environ["QA_SMOKE_RUN_ID"],
                            "release_sha": os.environ["EXPECTED_SHA"], "operation": operation},
                    "QA_RECYCLE_RECORD_BINDING_INVALID")
            present[operation] = True
    require(bool(present.get("POST-ATTEMPT")) == bool(present.get("POST")),
            "QA_RECYCLE_POST_OUTCOME_UNCERTAIN")
    require(not present.get("DELETE") or present.get("POST"), "QA_RECYCLE_DELETE_WITHOUT_POST")
    return int(bool(present.get("POST"))) + int(bool(present.get("DELETE")))


def record_recycle(operation):
    private = state.directory(os.environ)
    name = {"POST-ATTEMPT": "version-post-attempt.json", "POST": "version-post.json",
            "DELETE": "version-delete.json"}[operation]
    state.write(private, name, {"run_id": os.environ["QA_SMOKE_RUN_ID"],
                               "release_sha": os.environ["EXPECTED_SHA"], "operation": operation})


def verified_held_secrets(*, is_final):
    entries = neg.management("secrets")
    approval, tag = inv.approved_credential(entries)
    require(hmac.compare_digest(tag, os.environ.get("QA_APPROVED_CREDENTIAL_TAG", "")),
            "QA_SMOKE_CREDENTIAL_DRIFT")
    if is_final:
        final_smoke.verify_credential(approval, tag)
        final_smoke.replacement.held_secrets(entries)
        return {row["name"]: row["value"] for row in entries}
    return secrets_map()


def held_inventory():
    count = recycle_count()
    is_final = final_smoke.selected(os.environ)
    if is_final:
        validate_functions(count)
    else:
        neg.inventory(count)
        neg.exact_function_set(count)
    return verified_held_secrets(is_final=is_final)


def validate_functions(recycles):
    rows = neg.function_inventory()
    if final_smoke.selected(os.environ):
        return final_smoke.inventory(rows, recycles)
    return versions.validate(rows, recycles)


def active_inventory(original, values):
    require(secrets_map() == {**original, **value_digests(values)},
            "QA_SMOKE_ACTIVATION_READBACK")
    require(os.environ.get("QA_APPROVED_PARSER_BUNDLE") ==
            (final_smoke.pin(os.environ) if final_smoke.selected(os.environ) else PIN) and recycle_count() == 1,
            "QA_RECYCLE_ACTIVE_PHASE_INVALID")
    # Exact code identities, JWT flags, hashes and the one recorded POST bump;
    # no provider credential or run-bound access digest is relaxed.
    functions = validate_functions(1)
    approval, tag = inv.approved_credential(neg.management("secrets"))
    if final_smoke.selected(os.environ):
        final_smoke.verify_credential(approval, tag)
    require(hmac.compare_digest(tag, os.environ.get("QA_APPROVED_CREDENTIAL_TAG", "")),
            "QA_SMOKE_CREDENTIAL_DRIFT")
    require(secrets_map() == {**original, **value_digests(values)} and
            validate_functions(1) == functions,
            "QA_SMOKE_ACTIVATION_READBACK_RACE")
    return {"project_ref": neg.REF, "credential_approval": approval,
            "credential_tag": tag, "functions": functions}


def mutate_secrets(method, body):
    require((method == "POST" and isinstance(body, list) and
             [item.get("name") for item in body] == list(NAMES)) or
            (method == "DELETE" and isinstance(body, list) and body and
             len(set(body)) == len(body) and set(body) <= set(NAMES)),
            "QA_SMOKE_SECRET_MUTATION_SCOPE")
    private = state.directory(os.environ)
    # Never block digest-scoped emergency revocation on a function drift check.
    # Missing/uncertain POST evidence prevents certification after cleanup.
    if method == "POST":
        require(recycle_count() == 0, "QA_RECYCLE_POST_ALREADY_USED")
        validate_functions(0)
        record_recycle("POST-ATTEMPT")
    require(not (private / ("version-post.json" if method == "POST" else
                            "version-delete.json")).exists(), "QA_RECYCLE_OPERATION_ALREADY_USED")
    status, _ = neg.http(neg.MGMT + "secrets",
                         {"Authorization": "Bearer " + os.environ["SUPABASE_ACCESS_TOKEN"]},
                         body, method=method, timeout=25)
    require(status in (200, 201, 204), "QA_SMOKE_SECRET_MUTATION_FAILED")
    # A separate recovery job has no private lifecycle directory. It may revoke
    # only its verified digests, but cannot certify a guessed version advance.
    if private.exists():
        record_recycle(method)


def admin_headers(key):
    return {"apikey": key, "Authorization": "Bearer " + key}


def admin_request(key, method, path, data=None):
    allowed = (method == "POST" and path in ("/auth/v1/admin/users", "/rest/v1/profiles")) or (
        method == "DELETE" and (re.fullmatch(r"/auth/v1/admin/users/" + UUID, path) or
         re.fullmatch(r"/rest/v1/(?:profiles|users)\?id=eq\." + UUID, path))) or (
        method == "GET" and re.fullmatch(r"/rest/v1/(?:profiles|users)\?id=eq\." + UUID + r"&select=id", path))
    require(allowed, "QA_SMOKE_ADMIN_SCOPE")
    return neg.http(neg.BASE + path, admin_headers(key), data, method=method)


def provision(db_env, key, public, run, slot, company, tokens):
    email = email_for(run, slot)
    require(not any(row["slot"] == slot for row in markers(db_env, run)), "QA_SMOKE_IDENTITY_EXISTS")
    password = secrets.token_hex(32) + "aA1!"
    status, user = admin_request(key, "POST", "/auth/v1/admin/users",
                                 {"email": email, "password": password, "email_confirm": True,
                                  "app_metadata": {"genie_qa_smoke_run": run, "genie_qa_smoke_slot": slot}})
    require(status in (200, 201) and isinstance(user, dict) and user.get("email") == email
            and re.fullmatch(UUID, user.get("id", "")), "QA_SMOKE_CREATE_FAILED")
    uid = user["id"]
    require(any(row["id"] == uid and row["slot"] == slot for row in markers(db_env, run)),
            "QA_SMOKE_CREATE_READBACK")
    if company is not None:
        status, _ = admin_request(key, "POST", "/rest/v1/profiles",
                                  {"id": uid, "role": "B2B_BUYER", "status": "approved",
                                   "is_approved": True, "company_id": company, "price_tier": "B2B",
                                   "email": email})
        require(status in (200, 201, 204), "QA_SMOKE_PROFILE_FAILED")
    issued_before = now()
    status, session = neg.http(neg.BASE + "/auth/v1/token?grant_type=password",
                              {"apikey": public}, {"email": email, "password": password}, method="POST")
    require(status == 200 and isinstance(session, dict) and
            isinstance(session.get("access_token"), str) and
            type(session.get("expires_in")) is int and 1200 <= session["expires_in"] <= 3600,
            "QA_SMOKE_SESSION_FAILED")
    token = session["access_token"]
    tokens[uid] = token
    require(smoke.identity(public, token) == (uid, company), "QA_SMOKE_AUTHORITY_DRIFT")
    absolute_expiry = issued_before + dt.timedelta(seconds=session["expires_in"])
    if "expires_at" in session:
        require(type(session["expires_at"]) is int and session["expires_at"] > 0,
                "QA_SMOKE_SESSION_EXPIRY_INVALID")
        absolute_expiry = min(absolute_expiry, dt.datetime.fromtimestamp(
            session["expires_at"], tz=dt.timezone.utc))
    return uid, token, absolute_expiry


def require_session_window(expiries, expires):
    require(len(expiries) == 3 and all(value > utc(expires) + dt.timedelta(seconds=FINALIZE_MARGIN)
                                      for value in expiries), "QA_SMOKE_SESSION_WINDOW_TOO_SHORT")


def check_isolation(public, identities):
    for index, (_, token) in enumerate(identities):
        status, rows = neg.http(neg.BASE + "/rest/v1/customer_order_drafts?select=id,company_id&order=id",
                                smoke.headers(public, token))
        expected = [] if index == 2 else [{"id": DRAFTS[index], "company_id": COMPANIES[index]}]
        require(status == 200 and rows == expected, "QA_SMOKE_CART_ISOLATION_FAILED")
        if index < 2:
            status, rows = neg.http(neg.BASE + "/rest/v1/customer_order_drafts?select=id&id=eq." +
                                    DRAFTS[1-index], smoke.headers(public, token))
            require(status == 200 and rows == [], "QA_SMOKE_CROSS_COMPANY_READ_FAILED")
    print("QA_SMOKE_TWO_BUYER_CART_ISOLATION_PASS", flush=True)


def reservation_connection(db_env):
    validate_target(db_env["PGDATABASE"], mode="apply")
    require(not any(k.startswith("PG") for k in os.environ), "AMBIENT_LIBPQ_ENV_DENIED")
    import psycopg2
    conn = psycopg2.connect(db_env["PGDATABASE"], sslmode="verify-full",
                            sslrootcert=db_env["PGSSLROOTCERT"], connect_timeout=10,
                            client_encoding="UTF8", options="-c statement_timeout=15000 -c lock_timeout=2000")
    try:
        conn.set_session(autocommit=False, readonly=False, isolation_level="SERIALIZABLE")
    except Exception:
        conn.close()
        raise
    return conn


def seed(db_env, run, ids, digests, expires, before_commit, *, is_followup=False):
    require(type(is_followup) is bool and (not is_followup or run == followup.FOLLOWUP_RUN),
            "QA_FOLLOWUP_FIXED_RUN_REQUIRED")
    is_final = run in (final_smoke.RUN, final_smoke.V17_RUN, final_smoke.FIVE_RUN)
    conn = reservation_connection(db_env)
    try:
        with conn.cursor() as cur:
            cur.execute("SELECT current_user, current_setting('transaction_read_only')")
            require(cur.fetchone() == ("postgres", "off"), "QA_SMOKE_DB_AUTHORITY")
            if run == final_smoke.FIVE_RUN:
                final_smoke.install(cur)
                cur.execute("""INSERT INTO genie_qa_parser_budget.five_slot_smoke_window
                (run_id,issued_at,expires_at,buyer_a,buyer_b,company_a,company_b,
                 text_sha,png_sha,pdf_sha,xlsx_sha)
                VALUES (%s,clock_timestamp(),%s,%s,%s,%s,%s,%s,%s,%s,%s)""",
                (run, expires, ids[0], ids[1], COMPANIES[0], COMPANIES[1],
                 *(digests[name] for name in ("text_sha","png_sha","pdf_sha","xlsx_sha"))))
            elif run == final_smoke.V17_RUN:
                final_smoke.install(cur)
                cur.execute("""INSERT INTO genie_qa_parser_budget.final_smoke_v17_window
                (run_id,issued_at,expires_at,buyer_a,buyer_b,company_a,company_b,
                 text_sha,png_sha,pdf_sha,wav_sha,xlsx_sha)
                VALUES (%s,clock_timestamp(),%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)""",
                (run, expires, ids[0], ids[1], COMPANIES[0], COMPANIES[1],
                 *(digests[name] for name in ("text_sha","png_sha","pdf_sha","wav_sha","xlsx_sha"))))
            elif is_final:
                final_smoke.install(cur)
                cur.execute("""INSERT INTO genie_qa_parser_budget.final_smoke_window
                (run_id,issued_at,expires_at,buyer_a,buyer_b,company_a,company_b,
                 text_sha,png_sha,pdf_sha,wav_sha,xlsx_sha)
                VALUES (%s,clock_timestamp(),%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)""",
                (run, expires, ids[0], ids[1], COMPANIES[0], COMPANIES[1],
                 *(digests[name] for name in ("text_sha","png_sha","pdf_sha","wav_sha","xlsx_sha"))))
            elif is_followup:
                cur.execute(followup.HISTORY)
                followup.validate_history(cur.fetchone()[0])
                cur.execute(followup_catalog.CATALOG)
                followup_catalog.validate((cur.fetchone()[0] + "\n").encode(), "after")
                cur.execute("""INSERT INTO genie_qa_parser_budget.followup_window
                (run_id,issued_at,expires_at,buyer_a,buyer_b,company_a,company_b,
                 text_sha,png_sha,pdf_sha,wav_sha,xlsx_sha)
                VALUES (%s,clock_timestamp(),%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)""",
                (run, expires, ids[0], ids[1], COMPANIES[0], COMPANIES[1],
                 *(digests[name] for name in ("text_sha","png_sha","pdf_sha","wav_sha","xlsx_sha"))))
            else:
                cur.execute(budget.SCHEMA_AFTER)
                budget.validate_after(cur.fetchone()[0], budget.source_sql()[2])
                cur.execute("""INSERT INTO genie_qa_parser_budget.run_window
                (run_id,issued_at,expires_at,buyer_a,buyer_b,company_a,company_b,
                 text_sha,png_sha,pdf_sha,wav_sha,xlsx_sha)
                VALUES (%s,clock_timestamp(),%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)""",
                (run, expires, ids[0], ids[1], COMPANIES[0], COMPANIES[1],
                 *(digests[name] for name in ("text_sha","png_sha","pdf_sha","wav_sha","xlsx_sha"))))
            require(cur.rowcount == 1, "QA_SMOKE_LEDGER_SEED_FAILED")
            cur.execute(final_smoke.ledger_query() if is_final else (followup.LEDGER if is_followup else LEDGER))
            rows = cur.fetchone()[0]
            require(isinstance(rows, list) and len(rows) == 1 and
                    rows[0]["run_id"] == run and rows[0]["reserved_mask"] == 0 and
                    rows[0]["buyer_a"] == ids[0] and rows[0]["buyer_b"] == ids[1] and
                    rows[0]["company_a"] == COMPANIES[0] and rows[0]["company_b"] == COMPANIES[1] and
                    all(rows[0][name] == digest for name, digest in digests.items()),
                    "QA_SMOKE_LEDGER_READBACK")
            # A staged row is invisible to other transactions, so no QA
            # provider reservation can succeed until this transaction commits.
            # Every slow setup check, including activation readback, must finish
            # before commit. Failure rolls back only the uncommitted insert.
            before_commit()
            neg.assert_exact_main()
            review(os.environ, 900)
            require((utc(expires)-now()).total_seconds() >= HANDOFF_MARGIN,
                    "QA_SMOKE_WINDOW_TOO_SHORT_BEFORE_COMMIT")
        conn.commit()
    finally:
        conn.rollback()
        conn.close()


def binding(run, ids, expires):
    access = json.dumps({"users": ids[:2], "expires_at": expires}, sort_keys=True,
                        separators=(",", ":"))
    return {NAMES[0]: access, NAMES[1]: run}


def value_digests(values):
    return {name: hashlib.sha256(value.encode()).hexdigest() for name, value in values.items()}


def revoke(values):
    revoke_expected(value_digests(values))


def revoke_expected(expected):
    require(isinstance(expected, dict) and set(expected) <= set(NAMES)
            and all(isinstance(digest, str) and re.fullmatch(r"[0-9a-f]{64}", digest)
                    for digest in expected.values()), "QA_SMOKE_REVOCATION_PROOF_INVALID")
    current = secrets_map()
    present = [name for name in NAMES if name in current]
    require(all(name in expected and hmac.compare_digest(current[name], expected[name])
                for name in present), "QA_SMOKE_FOREIGN_ACCESS_DO_NOT_DELETE")
    if present:
        mutate_secrets("DELETE", present)
    require(not set(NAMES).intersection(secrets_map()), "QA_SMOKE_ACCESS_REMAINS")


def write_revocation_proof(private, run, env, values):
    require(set(values) == set(NAMES) and values[NAMES[1]] == run,
            "QA_SMOKE_REVOCATION_PROOF_INVALID")
    record = {
        "run_id": run, "release_sha": env["EXPECTED_SHA"],
        "digests": value_digests(values),
    }
    state.write(private, "revocation.json", record)
    # Digest-only copy outside the private directory. The workflow uploads it so
    # a separately authorized recovery run can read it even when no ledger row
    # was ever committed. It holds no secret value and no credential digest.
    state.export_record(private, record)


def valid_proof_digests(record, run, release_sha):
    require(set(record) == {"run_id", "release_sha", "digests"}
            and record["run_id"] == run and isinstance(record["release_sha"], str)
            and re.fullmatch(r"[0-9a-f]{40}", record["release_sha"])
            and record["release_sha"] == release_sha,
            "QA_SMOKE_REVOCATION_PROOF_INVALID")
    expected = record["digests"]
    require(isinstance(expected, dict) and set(expected) == set(NAMES)
            and all(isinstance(digest, str) and re.fullmatch(r"[0-9a-f]{64}", digest)
                    for digest in expected.values())
            and hmac.compare_digest(expected[NAMES[1]], hashlib.sha256(run.encode()).hexdigest()),
            "QA_SMOKE_REVOCATION_PROOF_INVALID")
    return expected


def local_revocation_proof(private, run, env):
    if not (private / "revocation.json").exists():
        # No recorded activation intent: any existing access is foreign.
        return {}
    return valid_proof_digests(state.read(private, "revocation.json"), run, env["EXPECTED_SHA"])


def recorded_revocation_proof(env, run):
    # A record downloaded from the original run's artifact. It is bound to the
    # original run UUID; its release SHA is the original release, which may
    # differ from the current main used by the fresh cleanup approval.
    path = env.get("QA_SMOKE_REVOCATION_RECORD", "")
    if not path:
        return None
    return valid_proof_digests(state.read_record(path), run,
                               env.get("QA_SMOKE_REVOCATION_RELEASE_SHA"))


def recovery_expected(db_env, env, run):
    """Digests recovery may revoke: the exact record, never reconstructed by
    committing, resetting or deleting a ledger row."""
    recorded = recorded_revocation_proof(env, run)
    try:
        from_ledger = value_digests(recover_values(db_env, run))
    except Exception:
        if recorded is None:
            raise
        # A failing ledger read must not block revocation of exact recorded digests.
        return recorded
    if recorded is None:
        return from_ledger
    require(not from_ledger or from_ledger == recorded, "QA_SMOKE_REVOCATION_PROOF_MISMATCH")
    return recorded


def verified_logout(public, uid, token):
    headers = smoke.headers(public, token)
    status, body = neg.http(neg.BASE + "/auth/v1/user", headers)
    if status in (401, 403):
        # Expired/revoked bearer: verified identity deletion and full session
        # census remain mandatory, but no arbitrary logout is attempted.
        return 204, None
    require(status == 200 and isinstance(body, dict) and body.get("id") == uid,
            "QA_SMOKE_LOGOUT_IDENTITY_MISMATCH")
    return neg.http(neg.BASE + "/auth/v1/logout?scope=global", headers, method="POST")


def cleanup_operation(failures, label, operation, *, readback=False):
    try:
        status, body = operation()
        if readback:
            require(status == 200 and body == [], "QA_SMOKE_CLEANUP_READBACK_FAILED")
        else:
            require(status in (200, 204), "QA_SMOKE_CLEANUP_OPERATION_FAILED")
        return True
    except Exception:
        failures.append(label)
        print("QA_SMOKE_CLEANUP_OPERATION_FAILED:" + label, flush=True)
        return False


def cleanup(db_env, key, public, run, tokens):
    failures = []
    # Enumeration must succeed: never infer ownership from an unverified ID.
    for row in markers(db_env, run):
        uid = row["id"]
        profile_path = "/rest/v1/profiles?id=eq." + uid
        user_path = "/rest/v1/users?id=eq." + uid
        profile_removed = cleanup_operation(
            failures, "profile", lambda: admin_request(key, "DELETE", profile_path))
        if uid in tokens:
            cleanup_operation(failures, "logout", lambda: verified_logout(public, uid, tokens[uid]))
        user_removed = cleanup_operation(
            failures, "user", lambda: admin_request(key, "DELETE", user_path))
        profile_absent = cleanup_operation(
            failures, "profile_readback", lambda: admin_request(key, "GET", profile_path + "&select=id"),
            readback=True)
        user_absent = cleanup_operation(
            failures, "user_readback", lambda: admin_request(key, "GET", user_path + "&select=id"),
            readback=True)
        # Retain the Auth marker if either public row might remain. A subsequent
        # scoped cleanup can retry it without guessing the identity's ownership.
        if profile_removed and user_removed and profile_absent and user_absent:
            cleanup_operation(failures, "auth", lambda: admin_request(
                key, "DELETE", "/auth/v1/admin/users/" + uid))
        else:
            failures.append("auth_marker_retained")
            print("QA_SMOKE_AUTH_MARKER_RETAINED", flush=True)
    remaining = markers(db_env, run)
    neg.scope(db_env)
    require(neg.snapshot(db_env) == neg.BASELINE, "QA_SMOKE_PRESERVATION_FAILED")
    if run == followup.FOLLOWUP_RUN:
        followup.validate_history(json.loads(neg.db(followup.HISTORY, db_env)))
    require(not failures and not remaining, "QA_SMOKE_CLEANUP_REQUIRED")



def recover_values(db_env, run):
    rows = ledger(db_env)
    if not rows:
        return {}
    row = rows[0]
    require(row.get("run_id") == run, "QA_SMOKE_FOREIGN_LEDGER")
    expires = dt.datetime.fromisoformat(row["expires_at"]).astimezone(dt.timezone.utc)
    return binding(run, [row["buyer_a"], row["buyer_b"]], expires.strftime("%Y-%m-%dT%H:%M:%SZ"))


def execute(db_env):
    env = os.environ
    phase = env.get("QA_SMOKE_PHASE")
    require(phase in ("prepare", "finalize"), "QA_SMOKE_PHASE_INVALID")
    context(env, live_main=phase != "finalize")
    run = run_id(env)
    if phase == "finalize":
        require(env["QA_AUTHORIZATION"] in (AUTH, followup.AUTH, final_smoke.FIVE_AUTH), "QA_SMOKE_FINALIZE_SCOPE")
        finalize(db_env, run, env)
        return
    if env["QA_AUTHORIZATION"] == RECOVERY:
        review(env, 120)
        rows = ledger(db_env)
        if rows:
            require(rows[0].get("run_id") == run and
                    dt.datetime.fromisoformat(rows[0]["expires_at"]) <= now(),
                    "QA_SMOKE_RECOVERY_REQUIRES_EXPIRED_OWN_WINDOW")
        expected = recovery_expected(db_env, env, run)
        try:
            revoke_expected(expected)
        finally:
            cleanup(db_env, service_key(env), neg.public_key(), run, {})
        if final_smoke.selected(env):
            require(not set(NAMES).intersection(secrets_map()), "QA_FINAL_SMOKE_ACCESS_REMAINS")
            final_smoke.close(db_env, run, reservation_connection)
            verified_held_secrets(is_final=True)
            if final_smoke.v17(env) or final_smoke.five(env):
                require(neg.snapshot(db_env) == neg.BASELINE, "QA_SMOKE_PRESERVATION_FAILED")
                print("QA_FIVE_SLOT_RECOVERY_CLEANUP_PASS" if final_smoke.five(env)
                      else "QA_V17_RECOVERY_CLEANUP_PASS", flush=True)
                return
            final_smoke.closed_inventory(neg.function_inventory())
        else:
            held_inventory()
        print("QA_SMOKE_RECOVERY_PRESERVATION_PASS", flush=True)
        return
    public = neg.public_key()
    key = service_key(env)
    require(env.get("GENIE_QA_SYNTHETIC_SMOKE_APPROVED") == "true", "QA_SMOKE_PROVIDER_NOT_APPROVED")
    expiry = review(env, 2100)
    neg.scope(db_env)
    if final_smoke.five(env):
        require(neg.db(final_smoke.FIVE_EXISTS, db_env) == b"false\n", "QA_FIVE_SLOT_RESERVATION_SPENT")
    require(neg.snapshot(db_env) == neg.BASELINE and not markers(db_env, run)
            and not ledger(db_env), "QA_SMOKE_BASELINE_CHANGED_OR_LEDGER_SPENT")
    original_secrets = held_inventory()
    is_followup = env["QA_AUTHORIZATION"] == followup.AUTH
    if final_smoke.five(env):
        final_smoke.replacement.v19_preservation(lambda sql: neg.db(sql, db_env))
    elif final_smoke.v17(env):
        final_smoke.replacement.v16_preservation(lambda sql: neg.db(sql,db_env))
    elif final_smoke.selected(env):
        final_smoke.replacement.preservation(db_env)
    elif is_followup:
        followup.validate_history(json.loads(neg.db(followup.HISTORY, db_env)))
        followup_catalog.validate(neg.db(followup_catalog.CATALOG, db_env), "after")
    else:
        budget.validate_after(json.loads(neg.db(budget.SCHEMA_AFTER, db_env)), budget.source_sql()[2])
    fixture_dir = Path(env["QA_SYNTHETIC_FIXTURE_DIR"])
    digests = smoke.approved_request_digests(fixture_dir, env["QA_APPROVED_MANIFEST_SHA256"])
    if final_smoke.five(env):
        del digests["wav_sha"]
    private = state.directory(env)
    state.create(private)
    state.write(private, "intent.json", {
        "run_id": run, "release_sha": env["EXPECTED_SHA"],
        "held_sha256": inventory_digest(original_secrets),
    })
    tokens = {}
    values = {}
    attempted_create = False
    prepared = False
    try:
        ids = []
        sessions = []
        session_expiries = []
        for slot, company in zip(SLOTS, COMPANIES, strict=True):
            neg.assert_exact_main()
            review(env, 1500)
            attempted_create = True
            uid, token, session_expiry = provision(db_env, key, public, run, slot, company, tokens)
            ids.append(uid)
            sessions.append((uid, token))
            session_expiries.append(session_expiry)
        require(len(set(ids)) == 3, "QA_SMOKE_IDENTITY_COLLISION")
        check_isolation(public, sessions)
        # Choose the one-shot window only after provisioning; reserve finalization
        # time within the original approval, and verify all session lifetimes.
        expires = min(expiry - dt.timedelta(seconds=FINALIZE_MARGIN), now() + dt.timedelta(minutes=23))
        expires = expires.replace(microsecond=0).strftime("%Y-%m-%dT%H:%M:%SZ")
        require_session_window(session_expiries, expires)
        require((utc(expires)-now()).total_seconds() >= PRESEED_MARGIN, "QA_SMOKE_WINDOW_TOO_SHORT")
        state.write(private, "sessions.json", {
            "run_id": run, "release_sha": env["EXPECTED_SHA"],
            "expires_at": expires, "sessions": sessions,
        })
        values = binding(run, ids, expires)
        # Persist only exact run-owned digests before the Management API can
        # mutate anything. Finalization can use this proof without a DB read.
        write_revocation_proof(private, run, env, values)

        def finish_setup():
            review(env, 1200)
            neg.assert_exact_main()
            require(secrets_map() == original_secrets, "QA_SMOKE_SECRET_DRIFT")
            mutate_secrets("POST", [{"name": name, "value": values[name]} for name in NAMES])
            active_before = active_inventory(original_secrets, values)
            state.write(private, "active.json", {
                "run_id": run, "release_sha": env["EXPECTED_SHA"],
                "snapshot_sha256": inventory_digest(active_before),
            })

        # Commit is the last remote setup operation. Do not reset or delete a
        # committed or ambiguously committed ledger, even if dispatch fails.
        seed(db_env, run, ids, digests, expires, finish_setup, is_followup=is_followup)
        prepared = True
        print("QA_SMOKE_PREPARE_PASS", flush=True)
    finally:
        if not prepared:
            # A failed prepare never intentionally leaves access enabled.
            # The always-run finalizer also reconciles ambiguous outcomes.
            try:
                revoke(values)
            finally:
                if attempted_create:
                    cleanup(db_env, key, public, run, tokens)
            require(held_inventory() == original_secrets, "QA_SMOKE_FINAL_SECRET_DRIFT")


def inventory_digest(value):
    raw = json.dumps(value, sort_keys=True, separators=(",", ":")).encode()
    return hashlib.sha256(raw).hexdigest()


def bound_record(record, run, env, field):
    require(set(record) == {"run_id", "release_sha", field}
            and record["run_id"] == run and record["release_sha"] == env["EXPECTED_SHA"]
            and isinstance(record[field], str)
            and re.fullmatch(r"[0-9a-f]{64}", record[field]),
            "QA_SMOKE_STATE_BINDING_INVALID")
    return record[field]


def finalize(db_env, run, env):
    private = state.directory(env)
    if not private.exists():
        require(env.get("QA_SMOKE_PROBE_OUTCOME") != "success",
                "QA_SMOKE_MISSING_INTENT")
        print("QA_SMOKE_NO_LOCAL_MUTATION_INTENT", flush=True)
        return
    state.validate_directory(private)
    intent = state.read(private, "intent.json")
    held_sha = bound_record(intent, run, env, "held_sha256")
    tokens = {}
    certified = False
    revoked = False
    try:
        if (private / "sessions.json").exists():
            sessions, _ = transport.session_data(private, env)
            tokens = dict(sessions)
        if env.get("QA_SMOKE_PROBE_OUTCOME") == "success":
            require(len(tokens) == 3, "QA_SMOKE_MISSING_SESSIONS")
            values = recover_values(db_env, run)
            require(bool(values), "QA_SMOKE_MISSING_LEDGER")
            active_sha = bound_record(state.read(private, "active.json"), run, env,
                                      "snapshot_sha256")
            original = {name: digest for name, digest in secrets_map().items()
                        if name not in NAMES}
            require(hmac.compare_digest(inventory_digest(original), held_sha),
                    "QA_SMOKE_ACTIVE_SECRET_DRIFT")
            require(hmac.compare_digest(inventory_digest(active_inventory(original, values)),
                                        active_sha), "QA_SMOKE_ACTIVE_INVENTORY_DRIFT")
            check_isolation(neg.public_key(), sessions)
            rows = ledger(db_env)
            mask = 47 if final_smoke.five(env) else 63
            require(len(rows) == 1 and rows[0]["run_id"] == run and
                    rows[0]["reserved_mask"] == mask, "QA_SMOKE_RESERVATION_MASK_NOT_COMPLETE")
            print("QA_SMOKE_FIVE_SLOT_RESERVATION_MASK_47" if final_smoke.five(env)
                  else "QA_SMOKE_SIX_SLOT_RESERVATION_MASK_63", flush=True)
            certified = True
    finally:
        try:
            try:
                revoke_expected(local_revocation_proof(private, run, env))
                revoked = True
            finally:
                cleanup(db_env, service_key(env), neg.public_key(), run, tokens)
            if final_smoke.selected(env):
                require(not set(NAMES).intersection(secrets_map()), "QA_FINAL_SMOKE_ACCESS_REMAINS")
                final_smoke.close(db_env, run, reservation_connection)
                require(neg.snapshot(db_env) == neg.BASELINE, "QA_SMOKE_PRESERVATION_FAILED")
            require(hmac.compare_digest(inventory_digest(held_inventory()), held_sha),
                    "QA_SMOKE_FINAL_SECRET_DRIFT")
        finally:
            # Keep the run/release-bound digest proof if revocation did not
            # complete: it is the only proof that lets recovery revoke exactly
            # this run's settings (and refuse any foreign one) without a ledger.
            state.remove(private, keep=() if revoked else ("revocation.json",))
    neg.assert_exact_main()
    require(certified, "QA_SMOKE_PROBE_NOT_CERTIFIED")
    approval_expiry = review(env, 1)
    require(now() < approval_expiry, "QA_SMOKE_FINALIZE_APPROVAL_EXPIRED")
    print("QA_SMOKE_LIFECYCLE_PASS; all 17 protected fingerprints unchanged", flush=True)


def interrupted(signum, frame):
    raise Denied("QA_SMOKE_INTERRUPTED")


def main():
    signal.signal(signal.SIGTERM, interrupted)
    with tempfile.TemporaryDirectory(prefix="genie-qa-smoke-") as tmp:
        cert = Path(tmp) / "ca.pem"
        cert.write_text(os.environ.get("QA_CA_CERT_PEM", ""), encoding="utf-8")
        cert.chmod(0o600)
        require(cert.stat().st_size > 0, "QA_SMOKE_CA_REQUIRED")
        execute({"PGDATABASE": os.environ["QA_DATABASE_URL"], "PGSSLROOTCERT": str(cert)})


if __name__ == "__main__":
    try:
        main()
    except Denied as exc:
        print("QA_SMOKE_STOP:" + str(exc), flush=True)
        raise SystemExit(1) from None
    except (Exception, KeyboardInterrupt):
        print("QA_SMOKE_STOP:RECONCILE_LIVE_STATE_BEFORE_RETRY", flush=True)
        raise SystemExit(1) from None
