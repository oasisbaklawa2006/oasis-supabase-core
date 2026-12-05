"""Protected, QA-only one-follow-up authority. No provider or Auth writes."""
import ast
import datetime as dt
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile

import negative_http_transport as neg
import parser_release_inventory as inv
import parser_function_versions as versions
import parser_followup_catalog as catalog
import parser_followup_contract as contract
from verify_qa_target import validate_target

WORKFLOW = "oasisbaklawa2006/oasis-supabase-core/.github/workflows/genie-qa-parser-followup-authority.yml@refs/heads/main"


def execute_ddl(cur):
    cur.execute("""CREATE TABLE genie_qa_parser_budget.followup_window (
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
  CHECK (run_id='c5c119ed-6986-4ce9-965d-a664a3a23c99'::uuid),
  CHECK (company_a='a6150000-0000-4000-8000-000000000001'::uuid AND company_b='a6150000-0000-4000-8000-000000000002'::uuid),
  CHECK (buyer_a <> buyer_b AND company_a <> company_b),
  CHECK (expires_at > issued_at AND expires_at <= issued_at + interval '1 hour'),
  CHECK (text_sha NOT IN (png_sha,pdf_sha,wav_sha,xlsx_sha)
    AND png_sha NOT IN (pdf_sha,wav_sha,xlsx_sha)
    AND pdf_sha NOT IN (wav_sha,xlsx_sha) AND wav_sha <> xlsx_sha)
);
ALTER TABLE genie_qa_parser_budget.followup_window ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON genie_qa_parser_budget.followup_window FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, UPDATE (reserved_mask) ON genie_qa_parser_budget.followup_window TO service_role;
CREATE POLICY followup_server_only ON genie_qa_parser_budget.followup_window
  FOR ALL TO service_role USING (true) WITH CHECK (true);
REVOKE UPDATE (reserved_mask) ON genie_qa_parser_budget.run_window FROM service_role;
CREATE FUNCTION genie_qa_parser_budget.protect_attempt_evidence()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path = ''
AS $body$
BEGIN
  IF TG_TABLE_SCHEMA <> 'genie_qa_parser_budget' OR TG_TABLE_NAME <> 'followup_window'
     OR TG_OP <> 'UPDATE' THEN RAISE EXCEPTION 'QA attempt evidence is immutable'; END IF;
  IF (to_jsonb(NEW)-'reserved_mask') IS DISTINCT FROM (to_jsonb(OLD)-'reserved_mask')
     OR (OLD.reserved_mask | NEW.reserved_mask) <> NEW.reserved_mask
     OR (OLD.reserved_mask # NEW.reserved_mask) NOT IN (1,2,4,8,16,32)
  THEN RAISE EXCEPTION 'QA attempt evidence or reservation is immutable'; END IF;
  RETURN NEW;
END;
$body$;
REVOKE ALL ON FUNCTION genie_qa_parser_budget.protect_attempt_evidence() FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION genie_qa_parser_budget.protect_attempt_evidence() TO service_role;
CREATE TRIGGER freeze_legacy_window BEFORE UPDATE OR DELETE
ON genie_qa_parser_budget.run_window FOR EACH ROW
EXECUTE FUNCTION genie_qa_parser_budget.protect_attempt_evidence();
CREATE TRIGGER freeze_legacy_truncate BEFORE TRUNCATE
ON genie_qa_parser_budget.run_window FOR EACH STATEMENT
EXECUTE FUNCTION genie_qa_parser_budget.protect_attempt_evidence();
CREATE TRIGGER protect_followup_row BEFORE UPDATE OR DELETE
ON genie_qa_parser_budget.followup_window FOR EACH ROW
EXECUTE FUNCTION genie_qa_parser_budget.protect_attempt_evidence();
CREATE TRIGGER protect_followup_truncate BEFORE TRUNCATE
ON genie_qa_parser_budget.followup_window FOR EACH STATEMENT
EXECUTE FUNCTION genie_qa_parser_budget.protect_attempt_evidence();
CREATE OR REPLACE FUNCTION public.genie_qa_reserve_parser_request_v1(
  p_run_id uuid, p_user_id uuid, p_company_id uuid,
  p_request_sha256 text, p_expires_at timestamptz
) RETURNS boolean
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
SET lock_timeout = '2s'
AS $body$
DECLARE
  w genie_qa_parser_budget.followup_window%ROWTYPE;
  slot integer;
BEGIN
  IF current_user <> 'service_role' THEN RETURN false; END IF;
  IF p_run_id IS NULL OR p_user_id IS NULL OR p_company_id IS NULL
     OR p_request_sha256 IS NULL OR p_expires_at IS NULL THEN RETURN false; END IF;
  IF NOT EXISTS (SELECT 1 FROM genie_qa_parser_budget.run_window
      WHERE singleton AND run_id='602d0f91-66c8-412f-8518-3bd3edf47694'::uuid
      AND reserved_mask=31 AND expires_at<clock_timestamp()) THEN RETURN false; END IF;
  SELECT * INTO w FROM genie_qa_parser_budget.followup_window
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
  UPDATE genie_qa_parser_budget.followup_window SET reserved_mask = w.reserved_mask | slot
    WHERE singleton = true AND run_id = p_run_id
      AND expires_at > clock_timestamp();
  RETURN FOUND;
END;
$body$;
REVOKE ALL ON FUNCTION public.genie_qa_reserve_parser_request_v1(uuid,uuid,uuid,text,timestamptz)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.genie_qa_reserve_parser_request_v1(uuid,uuid,uuid,text,timestamptz)
  TO service_role;
""")


def now():
    return dt.datetime.now(dt.timezone.utc)


def validate_context(env):
    neg.require(env.get("GITHUB_ACTIONS") == "true" and env.get("GITHUB_EVENT_NAME") == "workflow_dispatch"
                and env.get("GITHUB_REPOSITORY") == "oasisbaklawa2006/oasis-supabase-core"
                and env.get("GITHUB_REF") == "refs/heads/main" and env.get("GITHUB_WORKFLOW_REF") == WORKFLOW
                and re.fullmatch(r"[0-9a-f]{40}", env.get("EXPECTED_SHA", ""))
                and env.get("GITHUB_WORKFLOW_SHA") == env.get("GITHUB_SHA") == env.get("EXPECTED_SHA")
                and env.get("QA_APPROVED_PARSER_BUNDLE") == versions.PIN,
                "QA_FOLLOWUP_CONTEXT_DENIED")
    validate_target(env.get("QA_DATABASE_URL", ""), mode="apply")
    neg.require(env.get("QA_FOLLOWUP_APPLY") in ("false", "true"), "QA_FOLLOWUP_MODE_INVALID")
    if env["QA_FOLLOWUP_APPLY"] == "false":
        neg.require(not any(env.get(name) for name in ("QA_AUTHORIZATION", "PRIOR_RUN", "PRIOR_ARTIFACT", "WINDOW_REFERENCE")),
                    "QA_FOLLOWUP_PREFLIGHT_INPUT_DENIED")
    else:
        neg.require(env.get("QA_AUTHORIZATION") == contract.UPGRADE_AUTH
                    and all(re.fullmatch(r"[1-9][0-9]*", env.get(name, ""))
                            for name in ("PRIOR_RUN", "PRIOR_ARTIFACT", "WINDOW_REFERENCE")),
                    "QA_FOLLOWUP_AUTHORITY_APPROVAL_REQUIRED")


def source_sql():
    data = (neg.ROOT / "scripts/genie-qa/parser_followup_candidate.sql").read_bytes()
    text = data.decode("utf-8")
    neg.require(text.count("BEGIN;\n") == 1 and text.endswith("COMMIT;\n"), "QA_FOLLOWUP_SQL_ENVELOPE")
    ddl = text.split("BEGIN;\n", 1)[1].removesuffix("COMMIT;\n")
    tree = ast.parse(Path(__file__).read_text())
    functions = [n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == "execute_ddl"]
    neg.require(len(functions) == 1, "QA_FOLLOWUP_SQL_LITERAL")
    calls = [n for n in ast.walk(functions[0]) if isinstance(n, ast.Call)
             and isinstance(n.func, ast.Attribute) and isinstance(n.func.value, ast.Name)
             and n.func.value.id == "cur" and n.func.attr == "execute"]
    neg.require(len(calls) == 1 and len(calls[0].args) == 1 and isinstance(calls[0].args[0], ast.Constant)
                and calls[0].args[0].value == ddl, "QA_FOLLOWUP_SQL_MIRROR_DRIFT")
    return hashlib.sha256(data).hexdigest()


def verify_window(env, minimum):
    import parser_budget_upgrade as budget
    comment = budget.read_github_comment(env, env["WINDOW_REFERENCE"])
    neg.require(comment.get("user", {}).get("login") == env.get("QA_WINDOW_APPROVER") == "dineshmutrejabackup-cmd"
                and comment.get("created_at") == comment.get("updated_at"), "QA_FOLLOWUP_REVIEW_INVALID")
    body = comment.get("body")
    neg.require(isinstance(body, str), "QA_FOLLOWUP_REVIEW_INVALID")
    lines = body.splitlines()
    required = ("QA-PARSER-EXCLUSIVE-WINDOW", "MAIN-MERGE-FREEZE", "QA-PARSER-ONE-FOLLOWUP-AUTHORITY-APPROVED",
                "release_sha=" + env["EXPECTED_SHA"], "preflight_run=" + env["PRIOR_RUN"],
                "preflight_artifact=" + env["PRIOR_ARTIFACT"], "legacy_run=" + contract.LEGACY_RUN,
                "legacy_sha256=" + contract.LEGACY_SHA, "followup_run=" + contract.FOLLOWUP_RUN)
    neg.require(all(lines.count(line) == 1 for line in required), "QA_FOLLOWUP_REVIEW_BINDING")
    for line in required:
        if "=" in line:
            neg.require([item for item in lines if item.startswith(line.split("=", 1)[0] + "=")] == [line],
                        "QA_FOLLOWUP_REVIEW_AMBIGUOUS")
    expiries = [line.removeprefix("expires_at=") for line in lines if line.startswith("expires_at=")]
    neg.require(len(expiries) == 1 and re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z", expiries[0]),
                "QA_FOLLOWUP_REVIEW_EXPIRY")
    try:
        expiry = dt.datetime.strptime(expiries[0], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc)
        created = dt.datetime.fromisoformat(comment["created_at"].replace("Z", "+00:00"))
    except (ValueError, KeyError):
        raise neg.Denied("QA_FOLLOWUP_REVIEW_EXPIRY") from None
    neg.require(created <= now() < expiry and expiry-created <= dt.timedelta(hours=1)
                and (expiry-now()).total_seconds() >= minimum, "QA_FOLLOWUP_REVIEW_EXPIRED")
    return expiry


def snapshot(db_env, phase):
    neg.scope(db_env)
    neg.require(neg.snapshot(db_env) == neg.BASELINE, "QA_FOLLOWUP_PROTECTED_STATE_DRIFT")
    contract.validate_history(json.loads(neg.db(contract.HISTORY, db_env)))
    catalog_sha = catalog.validate(neg.db(catalog.CATALOG, db_env), phase)
    functions = versions.validate(neg.function_inventory(), 0)
    entries = neg.management("secrets")
    _, tag = inv.approved_credential(entries)
    neg.require(not {r["name"] for r in entries}.intersection({"GENIE_QA_PARSER_ACCESS", "GENIE_QA_SMOKE_RUN_ID"})
                and hmac.compare_digest(tag, os.environ.get("QA_APPROVED_CREDENTIAL_TAG", "")),
                "QA_FOLLOWUP_MUST_BE_HELD")
    secret_map = {r["name"]: r.get("value") for r in entries}
    neg.require(len(secret_map) == len(entries) and all(isinstance(v, str) and re.fullmatch(r"[0-9a-f]{64}", v)
                                                     for v in secret_map.values()), "QA_FOLLOWUP_SECRET_INVENTORY")
    if phase == "after":
        neg.require(json.loads(neg.db(contract.LEDGER, db_env)) == [], "QA_FOLLOWUP_WINDOW_ALREADY_USED")
    return {"project_ref": neg.REF, "release_sha": os.environ["EXPECTED_SHA"], "phase": phase,
            "legacy_run": contract.LEGACY_RUN, "legacy_sha256": contract.LEGACY_SHA,
            "followup_run": contract.FOLLOWUP_RUN, "catalog_sha256": catalog_sha,
            "protected_sha256": neg.BASELINE, "ddl_sha256": source_sql(), "functions": functions,
            "credential_tag": tag, "secret_inventory_sha256": hashlib.sha256(
                json.dumps(secret_map, sort_keys=True, separators=(",", ":")).encode()).hexdigest()}


def read_prior(path):
    neg.require(path.is_absolute() and path.name == "preflight.json"
                and not path.parent.is_symlink(), "QA_FOLLOWUP_PRIOR_EVIDENCE_INVALID")
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as handle:
        info = os.fstat(handle.fileno())
        neg.require(stat.S_ISREG(info.st_mode) and 0 < info.st_size <= 32768,
                    "QA_FOLLOWUP_PRIOR_EVIDENCE_INVALID")
        data = handle.read(32769)
    neg.require(0 < len(data) <= 32768, "QA_FOLLOWUP_PRIOR_EVIDENCE_INVALID")
    result = json.loads(data)
    neg.require(isinstance(result, dict), "QA_FOLLOWUP_PRIOR_EVIDENCE_INVALID")
    return result


def apply(db_env, env, before):
    # The independent reviewer binds the exact successful immutable preflight.
    prior = read_prior(Path(env["RUNNER_TEMP"]) / "prior-followup" / "preflight.json")
    neg.require(prior == before, "QA_FOLLOWUP_PREFLIGHT_DRIFT")
    deadline = verify_window(env, 900)
    neg.assert_exact_main()
    validate_target(db_env["PGDATABASE"], mode="apply")
    neg.require(not any(k.startswith("PG") for k in os.environ), "AMBIENT_LIBPQ_ENV_DENIED")
    import psycopg2
    conn = psycopg2.connect(db_env["PGDATABASE"], sslmode="verify-full", sslrootcert=db_env["PGSSLROOTCERT"],
                            connect_timeout=10, options="-c statement_timeout=30000 -c lock_timeout=2000")
    try:
        conn.set_session(readonly=False, autocommit=False, isolation_level="SERIALIZABLE")
        with conn.cursor() as cur:
            cur.execute("SELECT current_user, current_setting('transaction_read_only')")
            neg.require(cur.fetchone() == ("postgres", "off"), "QA_FOLLOWUP_DB_AUTHORITY")
            cur.execute("SELECT run_id::text FROM genie_qa_parser_budget.run_window WHERE singleton FOR UPDATE")
            neg.require(cur.fetchall() == [(contract.LEGACY_RUN,)], "QA_FOLLOWUP_HISTORY_SCOPE")
            cur.execute(contract.HISTORY)
            contract.validate_history(cur.fetchone()[0])
            cur.execute(catalog.CATALOG)
            catalog.validate((cur.fetchone()[0] + "\n").encode(), "before")
            neg.assert_exact_main()
            verify_window(env, 900)
            execute_ddl(cur)
            cur.execute(catalog.CATALOG)
            catalog.validate((cur.fetchone()[0] + "\n").encode(), "after")
            cur.execute(contract.HISTORY)
            contract.validate_history(cur.fetchone()[0])
            cur.execute(neg.census_select())
            neg.require(hashlib.sha256((cur.fetchone()[0] + "\n").encode()).hexdigest() == neg.BASELINE,
                        "QA_FOLLOWUP_TRANSACTION_PRESERVATION_FAILED")
            neg.assert_exact_main()
            verify_window(env, 120)
            neg.require(now() < deadline, "QA_FOLLOWUP_ORIGINAL_WINDOW_EXPIRED")
        conn.commit()
    finally:
        conn.rollback()
        conn.close()
    observed = snapshot(db_env, "after")
    neg.require({k: v for k, v in observed.items() if k not in ("phase", "catalog_sha256")} ==
                {k: v for k, v in before.items() if k not in ("phase", "catalog_sha256")},
                "QA_FOLLOWUP_POSTCOMMIT_DRIFT")
    neg.require(now() < deadline, "QA_FOLLOWUP_ORIGINAL_WINDOW_EXPIRED")
    return observed


def main():
    env = os.environ
    validate_context(env)
    neg.assert_exact_main()
    with tempfile.TemporaryDirectory(prefix="qa-followup-") as tmp:
        ca = Path(tmp) / "ca.pem"
        ca.write_text(env.get("QA_CA_CERT_PEM", ""))
        ca.chmod(0o600)
        neg.require(ca.stat().st_size > 0, "QA_FOLLOWUP_CA_REQUIRED")
        db_env = {"PGDATABASE": env["QA_DATABASE_URL"], "PGSSLROOTCERT": str(ca)}
        before = snapshot(db_env, "before")
        out = Path(env["RUNNER_TEMP"]) / "followup-output"
        out.mkdir(exist_ok=False)
        if env["QA_FOLLOWUP_APPLY"] == "true":
            result, name = apply(db_env, env, before), "apply-result.json"
        else:
            result, name = before, "preflight.json"
        (out / name).write_text(json.dumps(result, sort_keys=True) + "\n")
    print("QA_FOLLOWUP_AUTHORITY_PASS:" + env["QA_FOLLOWUP_APPLY"], flush=True)


if __name__ == "__main__":
    try:
        main()
    except neg.Denied as exc:
        print("QA_FOLLOWUP_STOP:" + str(exc), flush=True)
        raise SystemExit(1) from None
    except Exception:
        print("QA_FOLLOWUP_STOP:RECONCILE_BEFORE_ANY_RETRY", flush=True)
        raise SystemExit(1) from None
