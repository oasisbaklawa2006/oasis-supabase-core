"""Protected QA-only parser v2 upgrade inventory and transactional budget DDL.

Never execute a provider request. No Auth or commercial records are written.
The direct QA database target, reviewed old bundle, frozen main and original
protected fingerprint are mandatory. No fallback to a production endpoint.
"""
import ast
import datetime as dt
import hashlib
import hmac
import http.client
import json
import os
import re
import sys
import tempfile
from pathlib import Path

import parser_release_inventory as inv
import parser_window
from negative_http_transport import (
    BASELINE, BUNDLES, Denied, ROOT, assert_exact_main, census_select, db,
    function_inventory, management, require, scope, snapshot,
)
from verify_qa_target import validate_target

V1_PIN = "06a7ce0c-6c54-4198-a915-021d63549a2f:1:829815d8e34bb24f1af4ffd0a8a7dfcad47545c09cdd0b30b3e6466b8f961d0a"
V1_SOURCE = "3328c1e4854dee201fdb955c5474c63dd5c631b1"
AUTHORIZATION = "AUTHORIZE-GENIE-QA-BUDGET-V2-UPGRADE"
SQL_PATH = ROOT / "scripts/genie-qa/parser_budget_candidate.sql"
SCHEMA_BEFORE = """SELECT jsonb_build_object(
    'schema',to_regnamespace('genie_qa_parser_budget') IS NOT NULL,
    'rpc_count',(SELECT count(*) FROM pg_proc p JOIN pg_namespace n
      ON n.oid=p.pronamespace WHERE n.nspname='public'
      AND p.proname='genie_qa_reserve_parser_request_v1'))"""
SCHEMA_AFTER = """SELECT jsonb_build_object(
    'schema_owner',(SELECT pg_get_userbyid(nspowner) FROM pg_namespace
      WHERE nspname='genie_qa_parser_budget'),
    'table_owner',(SELECT pg_get_userbyid(relowner) FROM pg_class
      WHERE oid='genie_qa_parser_budget.run_window'::regclass),
    'rls',(SELECT relrowsecurity FROM pg_class
      WHERE oid='genie_qa_parser_budget.run_window'::regclass),
    'rows',(SELECT count(*) FROM genie_qa_parser_budget.run_window),
    'table_count',(SELECT count(*) FROM pg_class c JOIN pg_namespace n
      ON n.oid=c.relnamespace WHERE n.nspname='genie_qa_parser_budget'
      AND c.relkind IN ('r','p','v','m','f')),
    'private_functions',(SELECT count(*) FROM pg_proc p JOIN pg_namespace n
      ON n.oid=p.pronamespace WHERE n.nspname='genie_qa_parser_budget'),
    'rpc_count',(SELECT count(*) FROM pg_proc p JOIN pg_namespace n
      ON n.oid=p.pronamespace WHERE n.nspname='public'
      AND p.proname='genie_qa_reserve_parser_request_v1'),
    'rpc_body',(SELECT prosrc FROM pg_proc WHERE oid=
      'public.genie_qa_reserve_parser_request_v1(uuid,uuid,uuid,text,timestamptz)'::regprocedure),
    'rpc_invoker',(SELECT NOT prosecdef FROM pg_proc WHERE oid=
      'public.genie_qa_reserve_parser_request_v1(uuid,uuid,uuid,text,timestamptz)'::regprocedure),
    'rpc_owner',(SELECT pg_get_userbyid(proowner) FROM pg_proc WHERE oid=
      'public.genie_qa_reserve_parser_request_v1(uuid,uuid,uuid,text,timestamptz)'::regprocedure),
    'trigger_body',(SELECT prosrc FROM pg_proc WHERE oid=
      'genie_qa_parser_budget.enforce_monotonic_mask()'::regprocedure),
    'trigger_invoker',(SELECT NOT prosecdef FROM pg_proc WHERE oid=
      'genie_qa_parser_budget.enforce_monotonic_mask()'::regprocedure),
    'trigger_owner',(SELECT pg_get_userbyid(proowner) FROM pg_proc WHERE oid=
      'genie_qa_parser_budget.enforce_monotonic_mask()'::regprocedure),
    'trigger_count',(SELECT count(*) FROM pg_trigger
      WHERE tgrelid='genie_qa_parser_budget.run_window'::regclass AND NOT tgisinternal),
    'trigger_enabled',(SELECT tgenabled='O' AND tgfoid=
      'genie_qa_parser_budget.enforce_monotonic_mask()'::regprocedure
      AND tgtype=19 AND tgqual IS NULL AND tgnargs=0
      AND tgattr::text=(SELECT attnum::text FROM pg_attribute
        WHERE attrelid=tgrelid AND attname='reserved_mask' AND NOT attisdropped)
      AND tgconstraint=0 AND NOT tgdeferrable AND NOT tginitdeferred
      AND tgoldtable IS NULL AND tgnewtable IS NULL
      FROM pg_trigger WHERE tgrelid='genie_qa_parser_budget.run_window'::regclass
      AND tgname='monotonic_reservation_mask'),
    'policy_count',(SELECT count(*) FROM pg_policies
      WHERE schemaname='genie_qa_parser_budget' AND tablename='run_window'),
    'schema_anon',has_schema_privilege('anon','genie_qa_parser_budget','USAGE'),
    'schema_auth',has_schema_privilege('authenticated','genie_qa_parser_budget','USAGE'),
    'schema_service',has_schema_privilege('service_role','genie_qa_parser_budget','USAGE'),
    'anon_rpc',has_function_privilege('anon',
      'public.genie_qa_reserve_parser_request_v1(uuid,uuid,uuid,text,timestamptz)','EXECUTE'),
    'auth_rpc',has_function_privilege('authenticated',
      'public.genie_qa_reserve_parser_request_v1(uuid,uuid,uuid,text,timestamptz)','EXECUTE'),
    'service_rpc',has_function_privilege('service_role',
      'public.genie_qa_reserve_parser_request_v1(uuid,uuid,uuid,text,timestamptz)','EXECUTE'),
    'anon_table',has_any_column_privilege('anon','genie_qa_parser_budget.run_window','SELECT,INSERT,UPDATE,REFERENCES')
      OR has_table_privilege('anon','genie_qa_parser_budget.run_window','DELETE,TRUNCATE,TRIGGER'),
    'auth_table',has_any_column_privilege('authenticated','genie_qa_parser_budget.run_window','SELECT,INSERT,UPDATE,REFERENCES')
      OR has_table_privilege('authenticated','genie_qa_parser_budget.run_window','DELETE,TRUNCATE,TRIGGER'),
    'service_extra',has_table_privilege('service_role','genie_qa_parser_budget.run_window','INSERT,DELETE,TRUNCATE,TRIGGER,REFERENCES')
      OR EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid=
      'genie_qa_parser_budget.run_window'::regclass AND attnum>0 AND NOT attisdropped
      AND attname<>'reserved_mask' AND has_column_privilege('service_role',
        'genie_qa_parser_budget.run_window',attnum,'UPDATE')),
    'service_select',has_table_privilege('service_role','genie_qa_parser_budget.run_window','SELECT'),
    'service_mask',has_column_privilege('service_role','genie_qa_parser_budget.run_window','reserved_mask','UPDATE')
)"""


def execute_protected_census(cur):
    # Fixed repository-reviewed statement; never compose SQL from runtime data.
    cur.execute("""SELECT jsonb_build_object(
  'auth.users', (SELECT jsonb_build_object('count', count(*), 'sha256', encode(sha256(convert_to(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text)::text, '[]'), 'UTF8')), 'hex')) FROM auth.users t),
  'auth.identities', (SELECT jsonb_build_object('count', count(*), 'sha256', encode(sha256(convert_to(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text)::text, '[]'), 'UTF8')), 'hex')) FROM auth.identities t),
  'auth.sessions', (SELECT jsonb_build_object('count', count(*), 'sha256', encode(sha256(convert_to(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text)::text, '[]'), 'UTF8')), 'hex')) FROM auth.sessions t),
  'auth.refresh_tokens', (SELECT jsonb_build_object('count', count(*), 'sha256', encode(sha256(convert_to(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text)::text, '[]'), 'UTF8')), 'hex')) FROM auth.refresh_tokens t),
  'auth.audit_log_entries', (SELECT jsonb_build_object('count', count(*), 'sha256', encode(sha256(convert_to(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text)::text, '[]'), 'UTF8')), 'hex')) FROM auth.audit_log_entries t),
  'public.users', (SELECT jsonb_build_object('count', count(*), 'sha256', encode(sha256(convert_to(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text)::text, '[]'), 'UTF8')), 'hex')) FROM public.users t),
  'public.profiles', (SELECT jsonb_build_object('count', count(*), 'sha256', encode(sha256(convert_to(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text)::text, '[]'), 'UTF8')), 'hex')) FROM public.profiles t),
  'public.companies', (SELECT jsonb_build_object('count', count(*), 'sha256', encode(sha256(convert_to(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text)::text, '[]'), 'UTF8')), 'hex')) FROM public.companies t),
  'public.b2b_applications', (SELECT jsonb_build_object('count', count(*), 'sha256', encode(sha256(convert_to(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text)::text, '[]'), 'UTF8')), 'hex')) FROM public.b2b_applications t),
  'public.customer_order_drafts', (SELECT jsonb_build_object('count', count(*), 'sha256', encode(sha256(convert_to(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text)::text, '[]'), 'UTF8')), 'hex')) FROM public.customer_order_drafts t),
  'public.customer_order_draft_lines', (SELECT jsonb_build_object('count', count(*), 'sha256', encode(sha256(convert_to(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text)::text, '[]'), 'UTF8')), 'hex')) FROM public.customer_order_draft_lines t),
  'public.customer_order_draft_audit_log', (SELECT jsonb_build_object('count', count(*), 'sha256', encode(sha256(convert_to(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text)::text, '[]'), 'UTF8')), 'hex')) FROM public.customer_order_draft_audit_log t),
  'public.products', (SELECT jsonb_build_object('count', count(*), 'sha256', encode(sha256(convert_to(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text)::text, '[]'), 'UTF8')), 'hex')) FROM public.products t),
  'public.product_pricing_rules', (SELECT jsonb_build_object('count', count(*), 'sha256', encode(sha256(convert_to(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text)::text, '[]'), 'UTF8')), 'hex')) FROM public.product_pricing_rules t),
  'public.product_moq_rules', (SELECT jsonb_build_object('count', count(*), 'sha256', encode(sha256(convert_to(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text)::text, '[]'), 'UTF8')), 'hex')) FROM public.product_moq_rules t),
  'public.orders', (SELECT jsonb_build_object('count', count(*), 'sha256', encode(sha256(convert_to(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text)::text, '[]'), 'UTF8')), 'hex')) FROM public.orders t),
  'storage.objects', (SELECT jsonb_build_object('count', count(*), 'sha256', encode(sha256(convert_to(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text)::text, '[]'), 'UTF8')), 'hex')) FROM storage.objects t)
)::text;""")
    row = cur.fetchone()
    require(isinstance(row, tuple) and len(row) == 1 and isinstance(row[0], str),
            "QA_CENSUS_INVALID")
    return hashlib.sha256((row[0] + "\n").encode("utf-8")).hexdigest()


def execute_budget_ddl(cur):
    # Fixed DDL, executed within the caller's serializable QA transaction.
    cur.execute("""CREATE SCHEMA genie_qa_parser_budget;
REVOKE ALL ON SCHEMA genie_qa_parser_budget FROM PUBLIC, anon, authenticated, service_role;
GRANT USAGE ON SCHEMA genie_qa_parser_budget TO service_role;

-- One immutable run, five distinct raw-body digests, six user-bound slots.
-- Only the mask can be changed by the server role; no insert/delete/refund RPC.
CREATE TABLE genie_qa_parser_budget.run_window (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  run_id uuid NOT NULL UNIQUE,
  issued_at timestamptz NOT NULL,
  expires_at timestamptz NOT NULL,
  buyer_a uuid NOT NULL,
  buyer_b uuid NOT NULL,
  company_a uuid NOT NULL,
  company_b uuid NOT NULL,
  text_sha text NOT NULL CHECK (text_sha ~ '^[0-9a-f]{64}$'),
  png_sha text NOT NULL CHECK (png_sha ~ '^[0-9a-f]{64}$'),
  pdf_sha text NOT NULL CHECK (pdf_sha ~ '^[0-9a-f]{64}$'),
  wav_sha text NOT NULL CHECK (wav_sha ~ '^[0-9a-f]{64}$'),
  xlsx_sha text NOT NULL CHECK (xlsx_sha ~ '^[0-9a-f]{64}$'),
  reserved_mask integer NOT NULL DEFAULT 0 CHECK (reserved_mask BETWEEN 0 AND 63),
  CHECK (buyer_a <> buyer_b AND company_a <> company_b),
  CHECK (expires_at > issued_at AND expires_at <= issued_at + interval '1 hour'),
  CHECK (text_sha NOT IN (png_sha,pdf_sha,wav_sha,xlsx_sha)
    AND png_sha NOT IN (pdf_sha,wav_sha,xlsx_sha)
    AND pdf_sha NOT IN (wav_sha,xlsx_sha) AND wav_sha <> xlsx_sha)
);
ALTER TABLE genie_qa_parser_budget.run_window ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON genie_qa_parser_budget.run_window FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, UPDATE (reserved_mask) ON genie_qa_parser_budget.run_window TO service_role;
CREATE POLICY budget_server_only ON genie_qa_parser_budget.run_window
  FOR ALL TO service_role USING (true) WITH CHECK (true);

-- The server role can reserve bits but cannot clear or reset a consumed slot.
-- No mutable counters in Edge memory are relied on for the aggregate bound.
CREATE FUNCTION genie_qa_parser_budget.enforce_monotonic_mask()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path = ''
AS $body$
BEGIN
  IF (OLD.reserved_mask | NEW.reserved_mask) <> NEW.reserved_mask
     OR (OLD.reserved_mask # NEW.reserved_mask) NOT IN (1,2,4,8,16,32)
  THEN RAISE EXCEPTION 'QA reservation must add exactly one unused slot';
  END IF;
  RETURN NEW;
END;
$body$;
REVOKE ALL ON FUNCTION genie_qa_parser_budget.enforce_monotonic_mask()
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION genie_qa_parser_budget.enforce_monotonic_mask() TO service_role;
CREATE TRIGGER monotonic_reservation_mask BEFORE UPDATE OF reserved_mask
ON genie_qa_parser_budget.run_window FOR EACH ROW
EXECUTE FUNCTION genie_qa_parser_budget.enforce_monotonic_mask();

CREATE FUNCTION public.genie_qa_reserve_parser_request_v1(
  p_run_id uuid, p_user_id uuid, p_company_id uuid,
  p_request_sha256 text, p_expires_at timestamptz
) RETURNS boolean
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
SET lock_timeout = '2s'
AS $body$
DECLARE
  w genie_qa_parser_budget.run_window%ROWTYPE;
  slot integer;
BEGIN
  IF current_user <> 'service_role' THEN RETURN false; END IF;
  IF p_run_id IS NULL OR p_user_id IS NULL OR p_company_id IS NULL
     OR p_request_sha256 IS NULL OR p_expires_at IS NULL THEN RETURN false; END IF;
  SELECT * INTO w FROM genie_qa_parser_budget.run_window
    WHERE singleton = true AND run_id = p_run_id FOR UPDATE;
  IF NOT FOUND OR w.expires_at <> p_expires_at
     OR clock_timestamp() < w.issued_at
     OR clock_timestamp() >= w.expires_at THEN RETURN false; END IF;
  IF p_user_id = w.buyer_a AND p_company_id = w.company_a THEN
    slot := CASE p_request_sha256 WHEN w.text_sha THEN 1
      WHEN w.png_sha THEN 4 WHEN w.pdf_sha THEN 8 WHEN w.wav_sha THEN 16
      WHEN w.xlsx_sha THEN 32 ELSE 0 END;
  ELSIF p_user_id = w.buyer_b AND p_company_id = w.company_b THEN
    slot := CASE p_request_sha256 WHEN w.text_sha THEN 2 ELSE 0 END;
  ELSE RETURN false;
  END IF;
  IF slot = 0 OR (w.reserved_mask & slot) <> 0 THEN RETURN false; END IF;
  UPDATE genie_qa_parser_budget.run_window SET reserved_mask = w.reserved_mask | slot
    WHERE singleton = true AND run_id = p_run_id
      AND expires_at > clock_timestamp();
  RETURN FOUND;
END;
$body$;
REVOKE ALL ON FUNCTION public.genie_qa_reserve_parser_request_v1(uuid,uuid,uuid,text,timestamptz)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.genie_qa_reserve_parser_request_v1(uuid,uuid,uuid,text,timestamptz)
  TO service_role;""")


def literal_statement(function_name):
    # Verify the SQL mirror against the actual literal passed to execute().
    # AST inspection is data-only; it never evaluates or executes source.
    tree = ast.parse(Path(__file__).read_text(encoding="utf-8"))
    functions = [node for node in tree.body
                 if isinstance(node, ast.FunctionDef) and node.name == function_name]
    require(len(functions) == 1, "QA_SQL_LITERAL_MISSING")
    calls = [node for node in ast.walk(functions[0])
             if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute)
             and isinstance(node.func.value, ast.Name) and node.func.value.id == "cur"
             and node.func.attr == "execute"]
    require(len(calls) == 1 and len(calls[0].args) == 1 and not calls[0].keywords
            and isinstance(calls[0].args[0], ast.Constant)
            and isinstance(calls[0].args[0].value, str), "QA_SQL_LITERAL_REQUIRED")
    return calls[0].args[0].value


def source_sql():
    data = SQL_PATH.read_bytes()
    text = data.decode("utf-8")
    require(text.count("BEGIN;\n") == 1 and text.endswith("\nCOMMIT;\n"),
            "QA_BUDGET_SQL_ENVELOPE_INVALID")
    ddl = text.split("BEGIN;\n", 1)[1].removesuffix("\nCOMMIT;\n")
    require(ddl == literal_statement("execute_budget_ddl"),
            "QA_BUDGET_SQL_MIRROR_DRIFT")
    require(census_select() == literal_statement("execute_protected_census"),
            "QA_CENSUS_SQL_MIRROR_DRIFT")
    bodies = re.findall(r"AS \$body\$(.*?)\$body\$;", ddl, flags=re.S)
    require(len(bodies) == 2, "QA_BUDGET_SQL_FUNCTION_COUNT")
    return ddl, hashlib.sha256(data).hexdigest(), bodies


def validate_before(value):
    require(value == {"schema": False, "rpc_count": 0}, "QA_BUDGET_OBJECT_ALREADY_EXISTS")


def validate_after(value, bodies):
    expected = {
        "schema_owner": "postgres", "table_owner": "postgres", "rls": True,
        "rows": 0, "table_count": 1, "private_functions": 1, "rpc_count": 1,
        "rpc_body": bodies[1], "rpc_invoker": True, "rpc_owner": "postgres",
        "trigger_body": bodies[0], "trigger_invoker": True, "trigger_owner": "postgres",
        "trigger_count": 1, "trigger_enabled": True, "policy_count": 1,
        "schema_anon": False, "schema_auth": False, "schema_service": True,
        "anon_rpc": False, "auth_rpc": False, "service_rpc": True,
        "anon_table": False, "auth_table": False, "service_extra": False,
        "service_select": True, "service_mask": True,
    }
    require(value == expected, "QA_BUDGET_SCHEMA_AUTHORITY_DRIFT")
    return {**{k: v for k, v in value.items() if not k.endswith("_body")},
            "rpc_body_sha256": hashlib.sha256(bodies[1].encode()).hexdigest(),
            "trigger_body_sha256": hashlib.sha256(bodies[0].encode()).hexdigest()}


def validate_inventory(rows, entries, version, env):
    approval, tag = inv.approved_credential(entries)
    require(hmac.compare_digest(tag, env.get("QA_APPROVED_CREDENTIAL_TAG", "")),
            "QA_PREFLIGHT_TAG_DRIFT")
    require(not {row["name"] for row in entries}.intersection(
        {"GENIE_QA_PARSER_ACCESS", "GENIE_QA_SMOKE_RUN_ID"}),
        "QA_PARSER_MUST_REMAIN_HELD")
    require(env.get("QA_APPROVED_PARSER_BUNDLE") == V1_PIN, "QA_V1_REVIEWED_PIN_REQUIRED")
    require(set(rows) == set(BUNDLES) | {"ai-order-parse"}, "QA_FUNCTION_INVENTORY_DRIFT")
    for slug, (old_version, digest) in BUNDLES.items():
        inv.validate_existing(slug, rows[slug], old_version, digest)
    parser = rows["ai-order-parse"]
    identity, _, old_digest = V1_PIN.split(":")
    require(parser.get("id") == identity and parser.get("slug") == "ai-order-parse"
            and type(parser.get("version")) is int and parser["version"] == version
            and parser.get("verify_jwt") is True and parser.get("status") == "ACTIVE",
            "QA_UPGRADE_PARSER_IDENTITY_DRIFT")
    digest = parser.get("ezbr_sha256")
    require(isinstance(digest, str) and re.fullmatch(r"[0-9a-f]{64}", digest)
            and ((version == 1 and digest == old_digest) or
                 (version == 2 and digest != old_digest)), "QA_UPGRADE_PARSER_DIGEST_DRIFT")
    return {"project_ref": inv.REF, "credential_approval": approval, "credential_tag": tag,
            "parser": {key: parser[key] for key in inv.FIELDS + ("id",)},
            "auth_functions": [{key: rows[slug][key] for key in inv.FIELDS}
                               for slug in sorted(BUNDLES)]}


def validate_context(env):
    require(env.get("GITHUB_ACTIONS") == "true"
            and env.get("GITHUB_EVENT_NAME") == "workflow_dispatch"
            and env.get("GITHUB_REPOSITORY") == "oasisbaklawa2006/oasis-supabase-core"
            and env.get("GITHUB_REF") == "refs/heads/main"
            and env.get("GITHUB_WORKFLOW_REF") ==
                "oasisbaklawa2006/oasis-supabase-core/.github/workflows/genie-qa-parser-budget-upgrade.yml@refs/heads/main"
            and env.get("GITHUB_WORKFLOW_SHA") == env.get("EXPECTED_SHA")
            and re.fullmatch(r"[0-9a-f]{40}", env.get("EXPECTED_SHA", ""))
            and env.get("GITHUB_SHA") == env.get("EXPECTED_SHA"), "QA_UPGRADE_SCOPE_DENIED")


def verify_deadline(env, now, minimum):
    require(env.get("QA_AUTHORIZATION") == AUTHORIZATION, "QA_UPGRADE_AUTHORIZATION_REQUIRED")
    path = Path(env.get("QA_WINDOW_DEADLINE_FILE", ""))
    require(path.is_file(), "QA_UPGRADE_WINDOW_REQUIRED")
    value = path.read_text(encoding="utf-8")
    require(re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\n", value),
            "QA_UPGRADE_WINDOW_INVALID")
    expires = dt.datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
    require(minimum <= (expires - now).total_seconds() <= 3600, "QA_UPGRADE_WINDOW_EXPIRED")


def verify_job_clock(env, now, minimum):
    # A separate clock from the review window: reserve actual runner time.
    path = Path(env.get("QA_JOB_START_FILE", ""))
    require(path.is_file(), "QA_JOB_CLOCK_REQUIRED")
    start = path.read_text(encoding="utf-8").strip()
    require(re.fullmatch(r"[0-9]{1,12}", start) is not None, "QA_JOB_CLOCK_INVALID")
    elapsed = now.timestamp() - int(start)
    require(0 <= elapsed <= 1800 - minimum, "QA_JOB_TIME_INSUFFICIENT")


def read_github_comment(env, reference):
    # The runner token is opaque. RFC 6750 bearer syntax permits punctuation,
    # including dots and hyphens in GitHub's stateless installation tokens.
    # Reject whitespace/control characters without logging credential material.
    require(isinstance(reference, str) and re.fullmatch(r"[1-9][0-9]*", reference) is not None,
            "QA_UPGRADE_WINDOW_REFERENCE_INVALID")
    token = env.get("GH_TOKEN", "")
    require(isinstance(token, str) and re.fullmatch(r"[A-Za-z0-9._~+/-]+=*", token) is not None,
            "QA_UPGRADE_WINDOW_TOKEN_REQUIRED")
    # Fixed TLS-verified API origin; no executable lookup, shell, proxy or redirects.
    try:
        connection = http.client.HTTPSConnection("api.github.com", timeout=30)
        try:
            connection.request(
                "GET",
                "/repos/oasisbaklawa2006/oasis-supabase-core/issues/comments/" + reference,
                headers={
                    "Authorization": "Bearer " + token,
                    "Accept": "application/vnd.github+json",
                    "User-Agent": "oasis-genie-qa-budget-upgrade",
                    "X-GitHub-Api-Version": "2022-11-28",
                },
            )
            response = connection.getresponse()
            require(response.status == 200, "QA_UPGRADE_WINDOW_HTTP_DENIED")
            raw = response.read(1_048_577)
            require(len(raw) <= 1_048_576, "QA_UPGRADE_WINDOW_RESPONSE_TOO_LARGE")
            comment = json.loads(raw)
            require(isinstance(comment, dict), "QA_UPGRADE_WINDOW_RESPONSE_INVALID")
        finally:
            connection.close()
    except Exception:
        raise Denied("QA_UPGRADE_WINDOW_READ_FAILED") from None
    require(str(comment.get("id")) == reference, "QA_UPGRADE_WINDOW_ID_DRIFT")
    require(comment.get("issue_url") ==
            "https://api.github.com/repos/oasisbaklawa2006/oasis-supabase-core/issues/495",
            "QA_UPGRADE_WINDOW_WRONG_ISSUE")
    return comment


def verify_comment_transport(env):
    # Exercise the very same HTTPS/token path with the actual job token during
    # read-only preflight. This is connectivity evidence, NOT writer approval.
    approval = env.get("APPROVAL_REFERENCE", "")
    match = re.fullmatch(r"Core#495:QA-PARSER-APPROVED:([1-9][0-9]*)", approval)
    require(match is not None, "QA_UPGRADE_TRANSPORT_REFERENCE_INVALID")
    read_github_comment(env, match.group(1))
    print("QA_WRITER_REST_TRANSPORT_PASS")


def verify_live_writer(env, minimum):
    comment = read_github_comment(env, env.get("WINDOW_REFERENCE", ""))
    now = dt.datetime.now(dt.timezone.utc)
    expires = parser_window.validate(comment, env, now, minimum)
    verify_deadline(env, now, minimum)
    require(Path(env["QA_WINDOW_DEADLINE_FILE"]).read_text(encoding="utf-8") == expires + "\n",
            "QA_UPGRADE_WINDOW_CHANGED")


def apply_schema(env, reviewed):
    _, digest, bodies = source_sql()
    # No credentials passed on argv or printed. Exact direct QA DSN and TLS.
    validate_target(env["PGDATABASE"], mode="apply")
    require(not any(k.startswith("PG") for k in os.environ), "AMBIENT_LIBPQ_ENV_DENIED")
    require(reviewed == {"schema": False, "rpc_count": 0, "sql_sha256": digest,
                         "protected_state_sha256": BASELINE}, "QA_BUDGET_PREFLIGHT_DRIFT")
    verify_job_clock(os.environ, dt.datetime.now(dt.timezone.utc), 1200)
    verify_live_writer(os.environ, 900)
    assert_exact_main()
    import psycopg2
    conn = None
    try:
        conn = psycopg2.connect(env["PGDATABASE"], sslmode="verify-full",
                                sslrootcert=env["PGSSLROOTCERT"], connect_timeout=10,
                                client_encoding="UTF8", options="-c statement_timeout=15000 -c lock_timeout=2000")
        conn.set_session(readonly=False, autocommit=False, isolation_level="SERIALIZABLE")
        with conn.cursor() as cur:
            cur.execute("SELECT current_user, current_setting('transaction_read_only')")
            require(cur.fetchone() == ("postgres", "off"), "QA_BUDGET_DB_AUTHORITY")
            cur.execute(SCHEMA_BEFORE)
            validate_before(cur.fetchone()[0])
            require(execute_protected_census(cur) == BASELINE, "QA_BASELINE_CHANGED")
            verify_live_writer(os.environ, 900)
            verify_job_clock(os.environ, dt.datetime.now(dt.timezone.utc), 1200)
            execute_budget_ddl(cur)
            cur.execute(SCHEMA_AFTER)
            evidence = validate_after(cur.fetchone()[0], bodies)
            require(execute_protected_census(cur) == BASELINE, "QA_PROTECTED_STATE_CHANGED")
            assert_exact_main()
            verify_live_writer(os.environ, 900)
            verify_job_clock(os.environ, dt.datetime.now(dt.timezone.utc), 1050)
        conn.commit()
        return evidence
    except Denied:
        raise
    except Exception:
        raise Denied("QA_BUDGET_APPLY_FAILED") from None
    finally:
        if conn is not None:
            try:
                conn.rollback()
            finally:
                conn.close()


def observe_schema(env, bodies, output, digest):
    # Failed apply may mean no commit or an ambiguous commit. Read the catalog
    # first; never query nonexistent tables or perform automatic recovery writes.
    before = json.loads(db(SCHEMA_BEFORE, env))
    # Persist a bounded, sanitized observation before any rejection or deeper
    # catalog query. Never archive arbitrary database output or assert that
    # preservation passed until the final independent snapshot is checked.
    schema = before.get("schema") if isinstance(before, dict) else None
    rpc_count = before.get("rpc_count") if isinstance(before, dict) else None
    observed = {
        "schema_state": "PARTIAL_OR_UNKNOWN",
        "schema": schema if type(schema) is bool else None,
        "rpc_count": rpc_count if type(rpc_count) is int and rpc_count >= 0 else None,
        "sql_sha256": digest,
    }
    Path(output).write_text(json.dumps(observed, sort_keys=True) + "\n", encoding="utf-8")
    if before == {"schema": False, "rpc_count": 0} and observed["schema"] is False and observed["rpc_count"] == 0:
        return {"schema_state": "ABSENT", **before}
    require(before == {"schema": True, "rpc_count": 1}
            and observed["schema"] is True and observed["rpc_count"] == 1,
            "QA_BUDGET_SCHEMA_PARTIAL_OR_UNKNOWN")
    return {"schema_state": "INSTALLED", **validate_after(json.loads(db(SCHEMA_AFTER, env)), bodies)}


def main():
    require(len(sys.argv) in (3, 4), "INVALID_ARGUMENT_COUNT")
    phase, output = sys.argv[1:3]
    validate_context(os.environ)
    assert_exact_main()
    if phase in ("inventory-before", "inventory-after"):
        result = validate_inventory(function_inventory(), management("secrets"),
                                    1 if phase == "inventory-before" else 2, os.environ)
        if phase == "inventory-before":
            verify_comment_transport(os.environ)
    else:
        require(phase in ("schema-before", "schema-apply", "schema-after", "schema-observe"), "INVALID_PHASE")
        dsn = os.environ.get("QA_DATABASE_URL", "")
        validate_target(dsn, mode="apply")
        _, digest, bodies = source_sql()
        with tempfile.TemporaryDirectory(prefix="qa-budget-") as tmp:
            ca = Path(tmp) / "ca.pem"
            ca.write_text(os.environ.get("QA_CA_CERT_PEM", ""), encoding="utf-8")
            ca.chmod(0o600)
            require(ca.stat().st_size > 0, "QA_CA_MISSING")
            env = {"PGDATABASE": dsn, "PGSSLROOTCERT": str(ca)}
            scope(env)
            require(snapshot(env) == BASELINE, "QA_BASELINE_CHANGED")
            if phase == "schema-before":
                value = json.loads(db(SCHEMA_BEFORE, env))
                validate_before(value)
                result = {**value, "sql_sha256": digest, "protected_state_sha256": BASELINE}
            elif phase == "schema-apply":
                require(len(sys.argv) == 4, "QA_BUDGET_PREFLIGHT_REQUIRED")
                result = apply_schema(env, json.loads(Path(sys.argv[3]).read_text()))
            elif phase == "schema-after":
                result = validate_after(json.loads(db(SCHEMA_AFTER, env)), bodies)
            else:
                result = observe_schema(env, bodies, output, digest)
            require(snapshot(env) == BASELINE, "QA_PROTECTED_STATE_CHANGED")
            result = {**result, "sql_sha256": digest, "protected_state_sha256": BASELINE}
    Path(output).write_text(json.dumps(result, sort_keys=True) + "\n", encoding="utf-8")
    print("QA_BUDGET_UPGRADE_PASS:" + phase)


if __name__ == "__main__":
    try:
        main()
    except Denied as exc:
        print("QA_BUDGET_UPGRADE_STOP:" + str(exc))
        raise SystemExit(1) from None
    except Exception:
        print("QA_BUDGET_UPGRADE_STOP:UNEXPECTED_FAILURE")
        raise SystemExit(1) from None
