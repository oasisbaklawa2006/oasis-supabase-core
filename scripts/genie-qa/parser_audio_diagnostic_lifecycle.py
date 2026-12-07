"""Protected one-case QA lifecycle. Execution requires a new live approval.

No direct provider client. The sole probe goes through the existing QA parser.
"""
import datetime as dt
import hashlib
import hmac
import json
import os
from pathlib import Path
import signal
import tempfile

import negative_http_transport as neg
import parser_release_inventory as inv
import parser_smoke_lifecycle as shared
import parser_smoke_state as private_io
import parser_followup_catalog as census
import parser_audio_diagnostic_contract as c
import parser_audio_diagnostic_controls as control
import parser_audio_diagnostic_state as state
from verify_qa_target import validate_target


def verify_followup_histories(read):
    from parser_final_smoke import LEDGER, V17_LEDGER
    from parser_held_replacement import histories as verify_spent, v16_histories

    if c.V19:
        v16_histories(read)
        neg.require(json.loads(read(V17_LEDGER)) == [], "AUDIO_V17_SMOKE_LEDGER_NOT_EMPTY")
    else:
        verify_spent(read)
        neg.require(json.loads(read(LEDGER)) == [], "AUDIO_FINAL_SMOKE_LEDGER_NOT_EMPTY")


def histories(db_env):
    c.history(json.loads(neg.db(c.HISTORY,db_env)))
    if c.FRESH:
        verify_followup_histories(lambda sql: neg.db(sql,db_env))


def inventory_map():
    rows = neg.management("secrets")
    neg.require(isinstance(rows,list) and all(isinstance(row,dict) and isinstance(row.get("name"),str) for row in rows),
                "AUDIO_SECRET_INVENTORY_INVALID")
    result = {row["name"]:row.get("value") for row in rows}
    neg.require(len(result)==len(rows) and all(isinstance(result[name],str) and len(result[name])==64
                and all(x in "0123456789abcdef" for x in result[name]) for name in shared.NAMES if name in result),
                "AUDIO_SECRET_INVENTORY_INVALID")
    return result


def secret_map():
    result = inventory_map()
    rows = [{"name":name,"value":digest} for name,digest in result.items()]
    inv.validate_secret_names(rows)
    neg.require(all(isinstance(value,str) and len(value)==64 and all(x in "0123456789abcdef" for x in value)
                for value in result.values()),"AUDIO_SECRET_INVENTORY_INVALID")
    reference,tag = inv.approved_credential(rows)
    neg.require(reference == c.PROVIDER_REFERENCE and hmac.compare_digest(tag,c.TAG) and hmac.compare_digest(tag,os.environ.get("QA_APPROVED_CREDENTIAL_TAG","")),
                "AUDIO_CREDENTIAL_DRIFT")
    return result


def held(count):
    values = secret_map()
    neg.require(not set(shared.NAMES).intersection(values), "AUDIO_MUST_BE_HELD")
    neg.require(shared.inventory_digest(values)==c.HELD_INVENTORY_SHA,"AUDIO_HELD_SECRET_DRIFT")
    c.functions(neg.function_inventory(),count)
    return values


def sentinel_absent(db_env):
    present = json.loads(neg.db(c.POLICY_SENTINEL_EXISTS,db_env))
    neg.require(present is False,"AUDIO_POLICY_SENTINEL_ASSIGNED")


def resume_ready(raw, read_rows):
    """Accept the reviewed installed catalog only while its one-use slot is empty."""
    installed = c.FRESH and hashlib.sha256(raw).hexdigest() == c.AFTER_CATALOG
    c.catalog(raw, installed)
    if installed:
        neg.require(read_rows() == [], "AUDIO_AUTHORITY_ALREADY_USED")
    return installed


def snapshot(db_env,env):
    sentinel_absent(db_env)
    neg.scope(db_env)
    neg.require(neg.snapshot(db_env)==neg.BASELINE and not shared.markers(db_env,c.RUN), "AUDIO_BASELINE_DRIFT")
    histories(db_env)
    raw_catalog = neg.db(census.CATALOG,db_env)
    resume_ready(raw_catalog, lambda: json.loads(neg.db(c.LEDGER,db_env)))
    return {**c.binding(env["EXPECTED_SHA"],env["QA_AUDIO_RECIPIENT_SHA"]),
        "catalog_sha256":hashlib.sha256(raw_catalog).hexdigest(),"protected_sha256":neg.BASELINE,"ddl_sha256":c.SQL_SHA,
        "secret_inventory_sha256":shared.inventory_digest(held(0)),
        "functions":c.functions(neg.function_inventory(),0),"provider_review_comment":env["QA_AUDIO_PROVIDER_REVIEW"],"policy_sentinel":c.POLICY_SENTINEL,
        **control.custody(env),"retention_hours":24}


def read_prior(env):
    run,artifact = env["PRIOR_RUN"],env["PRIOR_ARTIFACT"]
    record = control.github(env,"/repos/oasisbaklawa2006/oasis-supabase-core/actions/runs/"+run)
    neg.require(record.get("head_sha")==env["EXPECTED_SHA"] and record.get("head_branch")=="main"
        and record.get("event")=="workflow_dispatch" and record.get("conclusion")=="success"
        and record.get("status")=="completed" and record.get("run_attempt")==1
        and record.get("display_title")=="QA audio preflight"
        and record.get("path")==c.WORKFLOW_PATH and record.get("actor",{}).get("login")=="oasisbaklawa2006",
        "AUDIO_PREFLIGHT_RUN_INVALID")
    control.artifact(env,artifact,run,"genie-qa-audio-preflight-"+env["EXPECTED_SHA"]+"-"+run)
    import parser_followup_upgrade as bounded
    # The bounded reader requires this exact harmless filename; downloaded
    # JSON is data only, never SQL or executable input.
    return bounded.read_prior(Path(env["RUNNER_TEMP"])/"prior-audio"/"preflight.json")


def connect(db_env):
    validate_target(db_env["PGDATABASE"],mode="apply")
    neg.require(not any(k.startswith("PG") for k in os.environ), "AMBIENT_LIBPQ_ENV_DENIED")
    import psycopg2
    connection = psycopg2.connect(db_env["PGDATABASE"],sslmode="verify-full",sslrootcert=db_env["PGSSLROOTCERT"],
        connect_timeout=10,client_encoding="UTF8",options="-c statement_timeout=30000 -c lock_timeout=2000")
    connection.set_session(readonly=False,autocommit=False,isolation_level="SERIALIZABLE")
    return connection


def transaction_checks(cur,after, *, protected=True):
    cur.execute("SELECT current_user,current_setting('transaction_read_only')")
    neg.require(cur.fetchone()==("postgres","off"), "AUDIO_DB_AUTHORITY_DENIED")
    cur.execute(c.HISTORY)
    c.history(cur.fetchone()[0])
    cur.execute(census.CATALOG)
    c.catalog((cur.fetchone()[0]+"\n").encode(),after)
    if protected:
        cur.execute(neg.census_select())
        neg.require(hashlib.sha256((cur.fetchone()[0]+"\n").encode()).hexdigest()==neg.BASELINE,"AUDIO_TRANSACTION_PRESERVATION_FAILED")


def apply_authority(db_env,env, expected_catalog=None):
    conn = connect(db_env)
    try:
        with conn.cursor() as cur:
            cur.execute("SELECT run_id FROM genie_qa_parser_budget.run_window FOR UPDATE")
            cur.execute("SELECT run_id FROM genie_qa_parser_budget.followup_window FOR UPDATE")
            cur.execute(census.CATALOG)
            raw_catalog = (cur.fetchone()[0]+"\n").encode()

            def locked_rows():
                if c.V19:
                    cur.execute("LOCK TABLE genie_qa_parser_budget.audio_v19_diagnostic IN SHARE ROW EXCLUSIVE MODE")
                else:
                    cur.execute("LOCK TABLE genie_qa_parser_budget.audio_final_diagnostic IN SHARE ROW EXCLUSIVE MODE")
                cur.execute(c.LEDGER)
                return cur.fetchone()[0]

            installed = resume_ready(raw_catalog, locked_rows)
            if expected_catalog is not None:
                neg.require(hashlib.sha256(raw_catalog).hexdigest()==expected_catalog,"AUDIO_PREFLIGHT_DRIFT")
            transaction_checks(cur,installed)
            neg.assert_exact_main()
            deadline = control.execution(env,1200)
            if c.FRESH:
                from parser_final_smoke import cursor_read
                verify_followup_histories(lambda sql: cursor_read(cur,sql))
                if c.V19:
                    cur.execute("SELECT set_config('genie_qa.v19_wav_target',%s,true)", (neg.REF,))
                else:
                    cur.execute("SELECT set_config('genie_qa.fresh_wav_target',%s,true)", (neg.REF,))
            if not installed:
                cur.execute(c.source_sql())
            transaction_checks(cur,True)
            neg.assert_exact_main()
            control.execution(env,1200)
            neg.require(control.now()<deadline,"AUDIO_ORIGINAL_WINDOW_EXPIRED")
        conn.commit()
    finally:
        try:
            conn.rollback()
        finally:
            conn.close()
    histories(db_env)
    c.catalog(neg.db(census.CATALOG,db_env),True)
    neg.require(json.loads(neg.db(c.LEDGER,db_env))==[],"AUDIO_AUTHORITY_ALREADY_USED")


def operation(path,name):
    state.write(path,name,{"run_id":c.RUN,"release_sha":os.environ["EXPECTED_SHA"]})


def recycles(path):
    present = {}
    for name in ("post-attempt.json","post.json","delete.json"):
        if (path/name).exists():
            neg.require(state.read(path,name)=={"run_id":c.RUN,"release_sha":os.environ["EXPECTED_SHA"]},"AUDIO_RECYCLE_RECORD_DRIFT")
            present[name]=True
    neg.require(bool(present.get("post-attempt.json"))==bool(present.get("post.json"))
        and (not present.get("delete.json") or present.get("post.json")),"AUDIO_RECYCLE_OUTCOME_UNCERTAIN")
    return int(bool(present.get("post.json")))+int(bool(present.get("delete.json")))


def mutate(method,values,path):
    if method=="POST":
        neg.require(set(values)==set(shared.NAMES) and recycles(path)==0,"AUDIO_ACTIVATION_SCOPE_DENIED")
        c.functions(neg.function_inventory(),0)
        operation(path,"post-attempt.json")
        body = [{"name":name,"value":values[name]} for name in shared.NAMES]
    else:
        neg.require(method=="DELETE" and values and set(values)<=set(shared.NAMES)
                    and not (path/"delete.json").exists(),"AUDIO_REVOCATION_SCOPE_DENIED")
        body = list(values)
    status,_ = neg.http(neg.MGMT+"secrets",{"Authorization":"Bearer "+os.environ["SUPABASE_ACCESS_TOKEN"]},
                        body,method=method,timeout=25)
    neg.require(status in (200,201,204),"AUDIO_SETTING_MUTATION_FAILED")
    operation(path,"post.json" if method=="POST" else "delete.json")


def revoke(path,env):
    proof = state.read(path,"revocation.json")
    neg.require(set(proof)=={"run_id","release_sha","digests"} and proof["run_id"]==c.RUN
        and proof["release_sha"]==env["EXPECTED_SHA"] and set(proof["digests"])==set(shared.NAMES),"AUDIO_REVOCATION_PROOF_INVALID")
    values = inventory_map()
    present = [name for name in shared.NAMES if name in values]
    neg.require(all(isinstance(proof["digests"][name],str) and len(proof["digests"][name])==64
        and hmac.compare_digest(values[name],proof["digests"][name]) for name in present),"AUDIO_FOREIGN_ACCESS_DO_NOT_DELETE")
    if present:
        # Digest-scoped emergency revocation must not be blocked by version
        # drift/uncertain POST metadata. Certification remains fail-closed.
        mutate("DELETE",present,path)
    neg.require(not set(shared.NAMES).intersection(inventory_map()),"AUDIO_ACCESS_REMAINS")


def seed(db_env,env,uid,expires,activate):
    conn = connect(db_env)
    try:
        with conn.cursor() as cur:
            # The one verified disposable Auth/profile/session is present.
            # Exact baseline17 is re-established unconditionally on cleanup.
            transaction_checks(cur,True,protected=False)
            insertion = """INSERT INTO genie_qa_parser_budget.audio_diagnostic
                (run_id,github_run_id,issued_at,expires_at,buyer,company,request_sha)
                VALUES(%s,%s,clock_timestamp(),%s,%s,%s,%s)"""
            if c.V19:
                insertion = """INSERT INTO genie_qa_parser_budget.audio_v19_diagnostic
                    (run_id,github_run_id,issued_at,expires_at,buyer,company,request_sha)
                    VALUES(%s,%s,clock_timestamp(),%s,%s,%s,%s)"""
            elif c.FRESH:
                insertion = """INSERT INTO genie_qa_parser_budget.audio_final_diagnostic
                    (run_id,github_run_id,issued_at,expires_at,buyer,company,request_sha)
                    VALUES(%s,%s,clock_timestamp(),%s,%s,%s,%s)"""
            cur.execute(insertion,(c.RUN,int(env["GITHUB_RUN_ID"]),expires,uid,c.COMPANY,c.fixture.REQUEST_SHA))
            neg.require(cur.rowcount==1,"AUDIO_SEED_FAILED")
            cur.execute(c.LEDGER)
            rows = cur.fetchone()[0]
            neg.require(len(rows)==1 and rows[0]["run_id"]==c.RUN and rows[0]["buyer"]==uid
                and rows[0]["github_run_id"]==int(env["GITHUB_RUN_ID"])
                and rows[0]["company"]==c.COMPANY and rows[0]["request_sha"]==c.fixture.REQUEST_SHA
                and rows[0]["reserved"] is False,"AUDIO_SEED_READBACK_FAILED")
            activate()
            neg.assert_exact_main()
            control.execution(env,900)
            neg.require((control.utc(expires)-control.now()).total_seconds()>=900,"AUDIO_HANDOFF_TOO_SHORT")
        conn.commit()
    finally:
        try:
            conn.rollback()
        finally:
            conn.close()


def prepare(db_env,env,before):
    neg.require(read_prior(env)==before,"AUDIO_PREFLIGHT_DRIFT")
    control.execution(env,1800)
    public,key = neg.public_key(),shared.service_key(env)
    path = state.directory(env)
    private_io.create(path)
    state.write(path,"intent.json",{**c.binding(env["EXPECTED_SHA"],env["QA_AUDIO_RECIPIENT_SHA"]),
                                   "held_sha256":before["secret_inventory_sha256"]})
    # Workflow has already retained durable possible-write intent. A failed or
    # ambiguous DDL commit may not be retried; the finalizer still reconciles.
    apply_authority(db_env,env,before["catalog_sha256"])
    tokens = {}
    # The separate always-run finalizer uses the durable ownership marker even
    # if provisioning raises before returning its session.
    uid,token,session_expiry = shared.provision(db_env,key,public,c.RUN,"a",c.COMPANY,tokens)
    deadline = control.execution(env,1500)
    expires = min(control.now()+dt.timedelta(minutes=19),deadline-dt.timedelta(seconds=120),
                  session_expiry-dt.timedelta(seconds=120)).replace(microsecond=0).strftime("%Y-%m-%dT%H:%M:%SZ")
    values = c.access_binding(uid,expires)
    proof = {"run_id":c.RUN,"release_sha":env["EXPECTED_SHA"],"digests":shared.value_digests(values)}
    state.write(path,"revocation.json",proof)
    state.output(env,"qa-audio-revocation.json",proof)
    state.write(path,"session.json",{**c.binding(env["EXPECTED_SHA"],env["QA_AUDIO_RECIPIENT_SHA"]),
        "uid":uid,"token":token,"expires_at":expires})
    print("QA_AUDIO_PROVISION_PASS; access remains held",flush=True)


def activate_phase(db_env,env):
    path = state.directory(env)
    session,intent = state.read(path,"session.json"),state.read(path,"intent.json")
    binding = c.binding(env["EXPECTED_SHA"],env["QA_AUDIO_RECIPIENT_SHA"])
    neg.require(all(session.get(k)==v and intent.get(k)==v for k,v in binding.items()),"AUDIO_STATE_BINDING_DRIFT")
    markers = shared.markers(db_env,c.RUN)
    neg.require(len(markers)==1 and markers[0]["id"]==session.get("uid") and markers[0]["slot"]=="a"
        and shared.smoke.identity(neg.public_key(),session.get("token"))==(session.get("uid"),c.COMPANY),
        "AUDIO_ACTIVE_BUYER_BINDING_INVALID")
    control.artifact(env,env["QA_AUDIO_REVOCATION_ARTIFACT"],env["GITHUB_RUN_ID"],
                     "genie-qa-audio-revocation-"+env["GITHUB_RUN_ID"])
    values = c.access_binding(session["uid"],session["expires_at"])
    neg.require(state.read(path,"revocation.json")=={"run_id":c.RUN,"release_sha":env["EXPECTED_SHA"],
                "digests":shared.value_digests(values)},"AUDIO_REVOCATION_PROOF_INVALID")
    sentinel_absent(db_env)
    original = held(0)
    neg.require(shared.inventory_digest(original)==intent["held_sha256"],"AUDIO_HELD_STATE_DRIFT")
    def activate():
        neg.assert_exact_main()
        control.execution(env,900)
        sentinel_absent(db_env)
        mutate("POST",values,path)
        neg.require(secret_map()=={**original,**shared.value_digests(values)},"AUDIO_ACTIVATION_READBACK_FAILED")
        c.functions(neg.function_inventory(),1)
        state.write(path,"active.json",{**binding,"expires_at":session["expires_at"]})
    seed(db_env,env,session["uid"],session["expires_at"],activate)
    print("QA_AUDIO_PREPARE_PASS",flush=True)


def finalize(db_env,env):
    path = state.directory(env)
    if not path.exists():
        print("QA_AUDIO_NO_MUTATION_INTENT",flush=True)
        return
    intent = state.read(path,"intent.json")
    neg.require(intent.get("run_id")==c.RUN and intent.get("release_sha")==env["EXPECTED_SHA"],"AUDIO_INTENT_DRIFT")
    tokens,revoked,session_problem,session = {},False,False,{}
    try:
        try:
            if (path/"revocation.json").exists():
                revoke(path,env)
            else:
                neg.require(not set(shared.NAMES).intersection(inventory_map()),"AUDIO_UNPROVEN_ACCESS_REQUIRES_RECONCILIATION")
            revoked=True
        finally:
            try:
                if (path/"session.json").exists():
                    session = state.read(path,"session.json")
                    neg.require(session.get("run_id")==c.RUN and session.get("release_sha")==env["EXPECTED_SHA"],"AUDIO_SESSION_DRIFT")
                    tokens[session["uid"]]=session["token"]
            except Exception:
                session_problem=True
            shared.cleanup(db_env,shared.service_key(env),neg.public_key(),c.RUN,tokens)
        histories(db_env)
        neg.require(shared.inventory_digest(held(recycles(path)))==intent["held_sha256"],"AUDIO_FINAL_HELD_STATE_DRIFT")
        c.catalog(neg.db(census.CATALOG,db_env),True)
        neg.assert_exact_main()
        neg.require(not session_problem,"AUDIO_SESSION_DRIFT")
        neg.require(env.get("QA_AUDIO_PROBE_OUTCOME")=="success" and (path/"capture.json").exists(),"AUDIO_DIAGNOSTIC_NOT_CAPTURED")
        result = state.read(path,"capture.json")
        neg.require(result.get("binding")==c.binding(env["EXPECTED_SHA"],intent["recipient_sha256"]),"AUDIO_CAPTURE_BINDING_DRIFT")
        envelope = json.loads(c.fixture.read_bounded(Path(env["RUNNER_TEMP"])/"qa-audio-result.enc.json",32768))
        neg.require(envelope.get("binding")==result["binding"] and type(result.get("oracle_matches")) is bool
            and hashlib.sha256(c.canonical(envelope)).hexdigest()==result.get("ciphertext_sha256"),"AUDIO_CIPHERTEXT_DRIFT")
        rows = json.loads(neg.db(c.LEDGER,db_env))
        neg.require(len(rows)==1 and rows[0]["run_id"]==c.RUN and rows[0]["reserved"] is True
            and rows[0]["buyer"]==session.get("uid") and rows[0]["github_run_id"]==int(env["GITHUB_RUN_ID"])
            and rows[0]["company"]==c.COMPANY and rows[0]["request_sha"]==c.fixture.REQUEST_SHA,"AUDIO_RESERVATION_NOT_PROVEN")
        state.output(env,"qa-audio-final.json",{"status":"diagnostic_capture_reconciled_not_certification",**result,
            "protected_sha256":neg.BASELINE,"catalog_sha256":c.AFTER_CATALOG})
        print("QA_AUDIO_CAPTURE_AND_CLEANUP_PASS; NOT_TRACK1_CERTIFICATION",flush=True)
    finally:
        state.remove(path,keep_revocation=not revoked)


def interrupted(signum,frame):
    raise neg.Denied("AUDIO_INTERRUPTED_RECONCILE")


def main():
    env = os.environ
    phase = env.get("QA_AUDIO_PHASE")
    neg.require(phase in ("prepare","activate","finalize"),"AUDIO_PHASE_INVALID")
    control.context(env,cleanup=phase=="finalize")
    validate_target(env.get("QA_DATABASE_URL",""),mode="apply")
    with tempfile.TemporaryDirectory(prefix="qa-audio-") as tmp:
        ca = Path(tmp)/"ca.pem"
        ca.write_text(env.get("QA_CA_CERT_PEM",""))
        ca.chmod(0o600)
        neg.require(ca.stat().st_size>0,"AUDIO_CA_REQUIRED")
        db_env = {"PGDATABASE":env["QA_DATABASE_URL"],"PGSSLROOTCERT":str(ca)}
        if phase=="finalize":
            finalize(db_env,env)
            return
        control.acceptance(env)
        c.source_sql()
        c.fixture.inspect_approved_fixture(Path(env["QA_SYNTHETIC_FIXTURE_DIR"]))
        neg.assert_exact_main()
        control.retention(env,env["QA_AUDIO_RETENTION_ARTIFACT"],"genie-qa-audio-retention-"+env["GITHUB_RUN_ID"])
        if phase=="activate":
            neg.require(env["QA_AUDIO_MODE"]=="diagnose","AUDIO_ACTIVATION_SCOPE_DENIED")
            activate_phase(db_env,env)
            return
        before = snapshot(db_env,env)
        if env["QA_AUDIO_MODE"]=="preflight":
            state.output(env,"preflight.json",before)
            print("QA_AUDIO_READ_ONLY_PREFLIGHT_PASS",flush=True)
        else:
            prepare(db_env,env,before)


if __name__=="__main__":
    signal.signal(signal.SIGTERM,interrupted)
    try:
        main()
    except neg.Denied as exc:
        print("QA_AUDIO_STOP:"+str(exc),flush=True)
        raise SystemExit(1) from None
    except (Exception,KeyboardInterrupt):
        print("QA_AUDIO_STOP:RECONCILE_BEFORE_ANY_RETRY",flush=True)
        raise SystemExit(1) from None
