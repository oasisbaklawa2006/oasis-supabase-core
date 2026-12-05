"""Protected QA-only parser v2 upgrade inventory and transactional budget DDL.

Never execute a provider request. No Auth or commercial records are written.
The direct QA database target, reviewed old bundle, frozen main and original
protected fingerprint are mandatory. No fallback to a production endpoint.
"""
import datetime as dt
import hashlib
import hmac
import json
import os
import re
import sys
import tempfile
from pathlib import Path

import parser_release_inventory as inv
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
    'service_mask',has_column_privilege('service_role','genie_qa_parser_budget.run_window','reserved_mask','UPDATE')
)"""


def source_sql():
    data = SQL_PATH.read_bytes()
    text = data.decode("utf-8")
    require(text.count("BEGIN;\n") == 1 and text.endswith("\nCOMMIT;\n"),
            "QA_BUDGET_SQL_ENVELOPE_INVALID")
    ddl = text.split("BEGIN;\n", 1)[1].removesuffix("\nCOMMIT;\n")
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
        "service_mask": True,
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


def apply_schema(env, reviewed, ddl, digest, bodies):
    # No credentials passed on argv or printed. Exact direct QA DSN and TLS.
    validate_target(env["PGDATABASE"], mode="apply")
    require(not any(k.startswith("PG") for k in os.environ), "AMBIENT_LIBPQ_ENV_DENIED")
    require(reviewed == {"schema": False, "rpc_count": 0, "sql_sha256": digest,
                         "protected_state_sha256": BASELINE}, "QA_BUDGET_PREFLIGHT_DRIFT")
    verify_deadline(os.environ, dt.datetime.now(dt.timezone.utc), 900)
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
            census = "SELECT encode(sha256(convert_to(t.census::text||chr(10),'UTF8')),'hex') FROM (" + census_select() + ") AS t(census)"
            cur.execute(census)
            require(cur.fetchone() == (BASELINE,), "QA_BASELINE_CHANGED")
            cur.execute(ddl)
            cur.execute(SCHEMA_AFTER)
            evidence = validate_after(cur.fetchone()[0], bodies)
            cur.execute(census)
            require(cur.fetchone() == (BASELINE,), "QA_PROTECTED_STATE_CHANGED")
            verify_deadline(os.environ, dt.datetime.now(dt.timezone.utc), 900)
            assert_exact_main()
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


def main():
    require(len(sys.argv) in (3, 4), "INVALID_ARGUMENT_COUNT")
    phase, output = sys.argv[1:3]
    validate_context(os.environ)
    assert_exact_main()
    if phase in ("inventory-before", "inventory-after"):
        result = validate_inventory(function_inventory(), management("secrets"),
                                    1 if phase == "inventory-before" else 2, os.environ)
    else:
        require(phase in ("schema-before", "schema-apply", "schema-after"), "INVALID_PHASE")
        dsn = os.environ.get("QA_DATABASE_URL", "")
        validate_target(dsn, mode="apply")
        ddl, digest, bodies = source_sql()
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
                result = apply_schema(env, json.loads(Path(sys.argv[3]).read_text()),
                                      ddl, digest, bodies)
            else:
                result = validate_after(json.loads(db(SCHEMA_AFTER, env)), bodies)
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
