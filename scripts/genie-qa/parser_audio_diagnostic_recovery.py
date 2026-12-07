"""Separately approved cleanup only. Never applies SQL, provisions or probes."""
import datetime as dt
import json
import os
from pathlib import Path
import tempfile

import negative_http_transport as neg
import parser_smoke_lifecycle as shared
import parser_smoke_state as private_io
import parser_audio_diagnostic_contract as c
import parser_audio_diagnostic_controls as control
import parser_audio_diagnostic_lifecycle as life
import parser_audio_diagnostic_state as state
from verify_qa_target import validate_target


def execute(db_env,env):
    original = control.github(env,"/repos/oasisbaklawa2006/oasis-supabase-core/actions/runs/"+env["RECOVERY_RUN"])
    neg.require(original.get("status")=="completed" and original.get("path")==c.WORKFLOW_PATH
        and original.get("display_title")=="QA audio diagnose"
        and original.get("head_branch")=="main" and original.get("event")=="workflow_dispatch"
        and original.get("actor",{}).get("login")=="oasisbaklawa2006"
        and env["RECOVERY_RUN"]!=env["GITHUB_RUN_ID"],"AUDIO_RECOVERY_ORIGINAL_RUN_INVALID")
    review = control.comment(env,env["QA_AUDIO_REVIEW"])
    control.lines(review,("QA-PARSER-EXCLUSIVE-WINDOW","QA-AUDIO-DIAGNOSTIC-CLEANUP-APPROVED",
        "release_sha="+env["EXPECTED_SHA"],"original_release_sha="+original["head_sha"],
        "original_run="+env["RECOVERY_RUN"],"diagnostic_run_id="+c.RUN,
        "revocation_artifact="+(env.get("RECOVERY_ARTIFACT") or "none")))
    expiry,created = control.utc(control.field(review,"expires_at")),control.utc(review["created_at"])
    neg.require(created<=control.now()<expiry and expiry-created<=dt.timedelta(hours=1)
        and (expiry-control.now()).total_seconds()>=120,"AUDIO_RECOVERY_WINDOW_EXPIRED")
    presence = ("SELECT (to_regclass('genie_qa_parser_budget.audio_final_diagnostic') IS NOT NULL)::text"
                if c.FRESH else "SELECT (to_regclass('genie_qa_parser_budget.audio_diagnostic') IS NOT NULL)::text")
    if c.V19:
        presence = "SELECT (to_regclass('genie_qa_parser_budget.audio_v19_diagnostic') IS NOT NULL)::text"
    present = json.loads(neg.db(presence,db_env))
    rows = json.loads(neg.db(c.LEDGER,db_env)) if present else []
    neg.require(isinstance(rows,list) and len(rows)<=1,"AUDIO_RECOVERY_LEDGER_INVALID")
    expected = None
    if rows:
        row = rows[0]
        neg.require(row.get("run_id")==c.RUN and row.get("github_run_id")==int(env["RECOVERY_RUN"])
            and row.get("company")==c.COMPANY and row.get("request_sha")==c.fixture.REQUEST_SHA
            and dt.datetime.fromisoformat(row["expires_at"])<=control.now(),"AUDIO_RECOVERY_REQUIRES_EXPIRED_OWN_ROW")
        expires = dt.datetime.fromisoformat(row["expires_at"]).astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        expected = {"run_id":c.RUN,"release_sha":original["head_sha"],
                    "digests":shared.value_digests(c.access_binding(row["buyer"],expires))}
    if env.get("RECOVERY_ARTIFACT"):
        control.artifact(env,env["RECOVERY_ARTIFACT"],env["RECOVERY_RUN"],"genie-qa-audio-revocation-"+env["RECOVERY_RUN"])
        proof = json.loads(c.fixture.read_bounded(Path(env["RUNNER_TEMP"])/"recovery-audio"/"qa-audio-revocation.json",32768))
        neg.require(isinstance(proof,dict) and set(proof)=={"run_id","release_sha","digests"}
            and proof["run_id"]==c.RUN and proof["release_sha"]==original["head_sha"]
            and isinstance(proof["digests"],dict) and set(proof["digests"])==set(shared.NAMES)
            and (expected is None or expected==proof),"AUDIO_RECOVERY_PROOF_INVALID")
        expected=proof
    path = state.directory(env)
    private_io.create(path)
    revoked=False
    try:
        try:
            if expected:
                state.write(path,"revocation.json",expected)
                life.revoke(path,{**env,"EXPECTED_SHA":original["head_sha"]})
            else:
                neg.require(not set(shared.NAMES).intersection(life.inventory_map()),"AUDIO_RECOVERY_DIGEST_PROOF_REQUIRED")
            revoked=True
        finally:
            shared.cleanup(db_env,shared.service_key(env),neg.public_key(),c.RUN,{})
        life.histories(db_env)
        values = life.secret_map()
        neg.require(shared.inventory_digest(values)==c.HELD_INVENTORY_SHA and not set(shared.NAMES).intersection(values),"AUDIO_RECOVERY_HELD_STATE_DRIFT")
        inventory = neg.function_inventory()
        observed = next((count for count in (0,1,2) if all(inventory.get(slug,{}).get("version")==start[1]+count
                            for slug,start in c.START.items())),None)
        neg.require(observed is not None,"AUDIO_RECOVERY_VERSION_RECONCILIATION_REQUIRED")
        c.functions(inventory,observed)
        print("QA_AUDIO_RECOVERY_PRESERVATION_PASS; NOT_DIAGNOSTIC_CERTIFICATION",flush=True)
    finally:
        state.remove(path,keep_revocation=not revoked)


def main():
    env=os.environ
    control.context(env,cleanup=True)
    neg.require(env["QA_AUDIO_MODE"]=="recover","AUDIO_RECOVERY_SCOPE_DENIED")
    validate_target(env.get("QA_DATABASE_URL",""),mode="apply")
    with tempfile.TemporaryDirectory(prefix="qa-audio-recovery-") as tmp:
        ca=Path(tmp)/"ca.pem"
        ca.write_text(env.get("QA_CA_CERT_PEM",""))
        ca.chmod(0o600)
        neg.require(ca.stat().st_size>0,"AUDIO_CA_REQUIRED")
        execute({"PGDATABASE":env["QA_DATABASE_URL"],"PGSSLROOTCERT":str(ca)},env)


if __name__=="__main__":
    try:
        main()
    except neg.Denied as exc:
        print("QA_AUDIO_RECOVERY_STOP:"+str(exc),flush=True)
        raise SystemExit(1) from None
    except Exception:
        print("QA_AUDIO_RECOVERY_STOP:RECONCILE_WITHOUT_RETRYING_PROVIDER",flush=True)
        raise SystemExit(1) from None
