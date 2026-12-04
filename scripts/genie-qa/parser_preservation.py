"""Read-only QA parser release preservation census using the existing protected driver."""
import json
import os
import sys
import tempfile
from pathlib import Path

from negative_http_transport import Denied, ROOT, db, require, snapshot
from verify_qa_target import validate_target


def main():
    require(len(sys.argv) == 2, "INVALID_ARGUMENT_COUNT")
    dsn = os.environ.get("QA_DATABASE_URL", "")
    validate_target(dsn, mode="apply")
    with tempfile.TemporaryDirectory(prefix="qa-parser-census-") as tmp:
        ca = Path(tmp) / "ca.pem"
        ca.write_text(os.environ.get("QA_CA_CERT_PEM", ""), encoding="utf-8")
        ca.chmod(0o600)
        require(ca.stat().st_size > 0, "QA_CA_MISSING")
        env = {"PGDATABASE": dsn, "PGSSLROOTCERT": str(ca)}
        versions = sorted(path.name.split("_", 1)[0] for path in
                          (ROOT / "supabase/migrations").glob("*.sql")
                          if path.name.split("_", 1)[0] <= "20261126060000")
        live = db("SELECT version FROM supabase_migrations.schema_migrations ORDER BY version",
                  env).decode().splitlines()
        require(len(versions) == 533 and versions == live, "QA_LEDGER_DRIFT")
        state = db("""SELECT jsonb_build_object(
            'eligible_rpc',to_regprocedure('public.customer_buyer_eligible_company_id()') IS NOT NULL,
            'pt409',position('PT409' in pg_get_functiondef('public.update_customer_order_draft_line_genie_if_quantity_v1(uuid,uuid,numeric,numeric)'::regprocedure))>0,
            'unsafe',(SELECT count(*) FROM pg_extension WHERE extname IN ('pg_cron','pg_net','http','dblink')),
            'cron',to_regclass('cron.job') IS NOT NULL
        )""", env)
        require(json.loads(state) == {"eligible_rpc": True, "pt409": True, "unsafe": 0, "cron": False},
                "QA_AUTHORITY_DRIFT")
        rpc_state = db("""SELECT jsonb_object_agg(p.oid::regprocedure::text,
            jsonb_build_object(
                'definition_sha256',encode(sha256(convert_to(pg_get_functiondef(p.oid),'UTF8')),'hex'),
                'owner',pg_get_userbyid(p.proowner),
                'acl',coalesce(p.proacl,acldefault('f',p.proowner))::text,
                'anon',has_function_privilege('anon',p.oid,'EXECUTE'),
                'authenticated',has_function_privilege('authenticated',p.oid,'EXECUTE'),
                'service_role',has_function_privilege('service_role',p.oid,'EXECUTE')
            )) FROM pg_proc p WHERE p.oid IN (
                'public.customer_buyer_eligible_company_id()'::regprocedure,
                'public.update_customer_order_draft_line_genie_if_quantity_v1(uuid,uuid,numeric,numeric)'::regprocedure
            )""", env)
        rpc_fingerprints = json.loads(rpc_state)
        require(isinstance(rpc_fingerprints, dict) and len(rpc_fingerprints) == 2,
                "QA_RPC_FINGERPRINT_INVALID")
        output = {"ledger_count": len(live), "latest_version": live[-1],
                  "protected_state_sha256": snapshot(env), "rpc_fingerprints": rpc_fingerprints}
    Path(sys.argv[1]).write_text(json.dumps(output, sort_keys=True) + "\n", encoding="utf-8")
    print("QA_PARSER_PRESERVATION_CENSUS_PASS")


if __name__ == "__main__":
    try:
        main()
    except Denied as exc:
        print("QA_PARSER_CENSUS_STOP:" + str(exc))
        raise SystemExit(1) from None
    except Exception:
        print("QA_PARSER_CENSUS_STOP:UNEXPECTED_FAILURE")
        raise SystemExit(1) from None
