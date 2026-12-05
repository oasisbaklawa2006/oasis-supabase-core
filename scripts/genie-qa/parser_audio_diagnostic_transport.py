"""Single least-privilege parser request; exact validated output encrypted in RAM."""
import hashlib
import os
from pathlib import Path
import re
import signal

import negative_http_transport as neg
import parser_authenticated_smoke as smoke
import parser_smoke_transport as shared
import parser_audio_diagnostic_contract as c
import parser_audio_diagnostic_controls as control
import parser_audio_diagnostic_crypto as crypto
import parser_audio_diagnostic_state as state


def context(env):
    neg.require(not any(env.get(k) for k in shared.PRIVILEGED) and not any(k.startswith("PG") for k in env),
                "AUDIO_TRANSPORT_PRIVILEGED_ENV_DENIED")
    neg.require(env.get("GITHUB_ACTIONS")=="true" and env.get("GITHUB_EVENT_NAME")=="workflow_dispatch"
        and env.get("GITHUB_REPOSITORY")=="oasisbaklawa2006/oasis-supabase-core" and env.get("GITHUB_REF")=="refs/heads/main"
        and env.get("GITHUB_ACTOR")==env.get("GITHUB_TRIGGERING_ACTOR")=="oasisbaklawa2006"
        and env.get("GITHUB_WORKFLOW_REF")==c.WORKFLOW and env.get("GITHUB_RUN_ATTEMPT")=="1"
        and re.fullmatch(r"[0-9a-f]{40}",env.get("EXPECTED_SHA",""))
        and env.get("GITHUB_SHA")==env.get("GITHUB_WORKFLOW_SHA")==env.get("EXPECTED_SHA")
        and env.get("QA_AUDIO_MODE")=="diagnose" and env.get("QA_APPROVED_AUDIO_PARSER_BUNDLE")==c.PIN
        and env.get("QA_AUTHORIZATION")==c.AUTH and env.get("QA_SMOKE_RUN_ID")==c.RUN,"AUDIO_TRANSPORT_CONTEXT_DENIED")
    _,digest = crypto.public_key(env.get("QA_AUDIO_RECIPIENT_PEM",""))
    neg.require(digest==env.get("QA_AUDIO_RECIPIENT_SHA"),"AUDIO_RECIPIENT_DRIFT")


def capture_record(body,binding):
    neg.require(isinstance(body,dict) and body.get("ok") is True,"AUDIO_PARSER_RESPONSE_INVALID")
    actual = smoke.canonical_lines(body.get("lines"))
    neg.require(all(0<len(line["productName"].strip())<=180 and 0<len(line["uom"].strip())<=40
        for line in body["lines"]),"AUDIO_CAPTURE_FIELDS_INVALID")
    selected = [{k:line[k] for k in ("productName","quantity","uom")} for line in body["lines"]]
    return {"binding":binding,"lines":selected,"oracle_matches":actual==smoke.EXPECTED,"retention_hours":24,
            "status":"synthetic_audio_diagnostic_not_certification"}


def run(env):
    context(env)
    path = state.directory(env)
    session,active = state.read(path,"session.json"),state.read(path,"active.json")
    binding = c.binding(env["EXPECTED_SHA"],env["QA_AUDIO_RECIPIENT_SHA"])
    neg.require(all(session.get(k)==v and active.get(k)==v for k,v in binding.items())
        and session.get("expires_at")==active.get("expires_at") and re.fullmatch(shared.UUID,session.get("uid",""))
        and isinstance(session.get("token"),str) and len(session["token"])<=8192
        and re.fullmatch(r"[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+",session["token"]),"AUDIO_SESSION_BINDING_INVALID")
    remaining = (control.utc(session["expires_at"])-control.now()).total_seconds()
    neg.require(600<=remaining<=1200,"AUDIO_PROBE_WINDOW_INVALID")
    directory = Path(env["QA_SYNTHETIC_FIXTURE_DIR"])
    c.fixture.inspect_approved_fixture(directory)
    raw = c.fixture.read_bounded(directory/"order.wav",1048576)
    request = smoke.request_bytes(smoke.media_request("order.wav","audio","audio/wav",raw))
    neg.require(hashlib.sha256(request).hexdigest()==c.fixture.REQUEST_SHA,"AUDIO_REQUEST_DRIFT")
    public = env.get("QA_PUBLISHABLE_KEY","")
    neg.require(re.fullmatch(r"sb_publishable_[A-Za-z0-9_-]+",public),"AUDIO_PUBLIC_KEY_REQUIRED")
    # Exclusive record before the sole HTTP call; no transport or workflow retry.
    state.write(path,"result.json",{"binding":binding,"status":"request_attempted"})
    status,body = neg.http(neg.BASE+"/functions/v1/ai-order-parse",smoke.headers(public,session["token"]),
                           raw=request,timeout=320)
    neg.require(status==200 and isinstance(body,dict) and body.get("ok") is True,"AUDIO_PARSER_RESPONSE_INVALID")
    record = capture_record(body,binding)
    envelope = crypto.seal(record,env["QA_AUDIO_RECIPIENT_PEM"],binding)
    state.output(env,"qa-audio-result.enc.json",envelope)
    # The attempted record stays exclusive; separate public proof has only a
    # ciphertext hash and boolean. Never log returned values or raw exceptions.
    state.write(path,"capture.json",{"binding":binding,"oracle_matches":record["oracle_matches"],
        "ciphertext_sha256":hashlib.sha256(c.canonical(envelope)).hexdigest()})
    print("QA_AUDIO_ENCRYPTED_CAPTURE_PASS; NOT_TRACK1_CERTIFICATION",flush=True)


def interrupted(signum,frame):
    raise neg.Denied("AUDIO_PROBE_DEADLINE")


if __name__=="__main__":
    signal.signal(signal.SIGTERM,interrupted)
    signal.signal(signal.SIGALRM,interrupted)
    signal.alarm(400)
    try:
        run(os.environ)
    except neg.Denied as exc:
        print("QA_AUDIO_TRANSPORT_STOP:"+str(exc),flush=True)
        raise SystemExit(1) from None
    except (Exception,KeyboardInterrupt):
        print("QA_AUDIO_TRANSPORT_STOP:REDACTED_FAILURE_NO_RETRY",flush=True)
        raise SystemExit(1) from None
