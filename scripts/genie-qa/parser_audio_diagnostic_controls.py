"""Independent contract/custody/execution approval and immutable artifact gates."""
import datetime as dt
import http.client
import hmac
import hashlib
import json
import re
from urllib.parse import urlsplit

import negative_http_transport as neg
import parser_budget_upgrade as budget
import parser_audio_diagnostic_contract as c
from parser_audio_diagnostic_crypto import public_key


def now():
    return dt.datetime.now(dt.timezone.utc)


def utc(value):
    neg.require(isinstance(value,str) and re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z",value), "AUDIO_UTC_INVALID")
    try:
        return dt.datetime.strptime(value,"%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc)
    except ValueError:
        raise neg.Denied("AUDIO_UTC_INVALID") from None


def comment(env, reference):
    value = budget.read_github_comment(env,reference)
    neg.require(value.get("user",{}).get("login")==env.get("QA_WINDOW_APPROVER")=="dineshmutrejabackup-cmd"
                and value.get("created_at")==value.get("updated_at") and isinstance(value.get("body"),str),
                "AUDIO_INDEPENDENT_REVIEW_REQUIRED")
    return value


def lines(value, required):
    body = value["body"].splitlines()
    for item in required:
        neg.require(body.count(item)==1, "AUDIO_REVIEW_BINDING_INVALID")
        if "=" in item:
            neg.require([row for row in body if row.startswith(item.split("=",1)[0]+"=")]==[item], "AUDIO_REVIEW_AMBIGUOUS")


def field(value,name):
    matches = [line[len(name)+1:] for line in value["body"].splitlines() if line.startswith(name+"=")]
    neg.require(len(matches)==1, "AUDIO_REVIEW_FIELD_INVALID")
    return matches[0]


def acceptance(env):
    value = comment(env,c.ACCEPTANCE)
    lines(value,("CORE495-AUDIO-DIAGNOSTIC-CONTRACT-ACCEPTED","contract_sha256="+c.SHA,
        "source_baseline=47b30b076e89d9bca767045d29d436d0f43e1d4b","authorization=SOURCE-IMPLEMENTATION-ONLY",
        "provider_requests_authorized_now=0","capture=owner-encrypted","retention_hours=24","existing_spent_ledgers=preserve"))


def custody(env):
    value = comment(env,env.get("QA_AUDIO_PROVIDER_REVIEW",""))
    project,mode,cap = (field(value,k) for k in ("provider_project","billing_mode","provider_cap_inr"))
    neg.require((project, mode, cap) == (c.PROVIDER_PROJECT, "free-tier-billing-disabled", "0"),
                "AUDIO_PROVIDER_CAP_UNPROVED")
    proof = urlsplit(field(value,"proof_reference"))
    neg.require(proof.scheme=="https" and proof.hostname in ("aistudio.google.com","console.cloud.google.com")
        and not proof.username and not proof.password and not proof.fragment
        and not re.search(r"(?:key|token|auth|secret)=",proof.query,re.I), "AUDIO_PROVIDER_PROOF_INVALID")
    lines(value,("QA-AUDIO-PROVIDER-CUSTODY-REVIEWED","credential_tag="+c.TAG,"key_project_binding=reviewed",
                 "cap_enforcement=reviewed","provider_retention_reviewed=true"))
    nonce,proof = field(value,"key_project_binding_nonce"),field(value,"key_project_binding_proof")
    digest = env.get("QA_GEMINI_APPROVED_DIGEST","")
    neg.require(all(re.fullmatch(r"[0-9a-f]{64}",item) for item in (nonce,proof,digest)),"AUDIO_PROVIDER_PAIRING_REQUIRED")
    expected = hmac.new(bytes.fromhex(digest),c.provider_proof_message(project,nonce),hashlib.sha256).hexdigest()
    neg.require(hmac.compare_digest(proof,expected),"AUDIO_PROVIDER_PAIRING_MISMATCH")
    created = utc(value["created_at"])
    neg.require(dt.timedelta(0)<=now()-created<=dt.timedelta(hours=24), "AUDIO_PROVIDER_REVIEW_STALE")
    return {"provider_project":project,"billing_mode":mode,"provider_cap_inr":cap}


def context(env, *, cleanup=False):
    neg.require(env.get("GITHUB_ACTIONS")=="true" and env.get("GITHUB_EVENT_NAME")=="workflow_dispatch"
        and env.get("GITHUB_REPOSITORY")=="oasisbaklawa2006/oasis-supabase-core" and env.get("GITHUB_REF")=="refs/heads/main"
        and env.get("GITHUB_ACTOR")==env.get("GITHUB_TRIGGERING_ACTOR")=="oasisbaklawa2006"
        and env.get("GITHUB_WORKFLOW_REF")==c.WORKFLOW and re.fullmatch(r"[0-9a-f]{40}",env.get("EXPECTED_SHA",""))
        and env.get("GITHUB_SHA")==env.get("GITHUB_WORKFLOW_SHA")==env.get("EXPECTED_SHA")
        and env.get("GITHUB_RUN_ATTEMPT")=="1"
        and re.fullmatch(r"[1-9][0-9]*",env.get("GITHUB_RUN_ID",""))
        and env.get("QA_SMOKE_RUN_ID")==c.RUN and env.get("QA_APPROVED_AUDIO_PARSER_BUNDLE")==c.PIN,
        "AUDIO_CONTEXT_DENIED")
    neg.require(env.get("QA_AUDIO_MODE") in ("preflight","diagnose","recover"), "AUDIO_MODE_INVALID")
    neg.require(not cleanup or env["QA_AUDIO_MODE"]!="preflight","AUDIO_PREFLIGHT_CLEANUP_DENIED")
    if env["QA_AUDIO_MODE"]!="recover":
        neg.require(not env.get("RECOVERY_RUN") and not env.get("RECOVERY_ARTIFACT"),"AUDIO_RECOVERY_INPUT_DENIED")
    if env["QA_AUDIO_MODE"]=="preflight":
        neg.require(not any(env.get(k) for k in ("QA_AUTHORIZATION","QA_AUDIO_REVIEW","PRIOR_RUN","PRIOR_ARTIFACT")),
                    "AUDIO_PREFLIGHT_WRITE_INPUT_DENIED")
    elif env["QA_AUDIO_MODE"]=="diagnose":
        neg.require(env.get("QA_AUTHORIZATION")==c.AUTH and all(re.fullmatch(r"[1-9][0-9]*",env.get(k,""))
                    for k in ("QA_AUDIO_REVIEW","PRIOR_RUN","PRIOR_ARTIFACT")), "AUDIO_EXECUTION_REVIEW_REQUIRED")
    else:
        neg.require(cleanup and env.get("QA_AUTHORIZATION")==c.CLEANUP
            and all(re.fullmatch(r"[1-9][0-9]*",env.get(k,"")) for k in ("QA_AUDIO_REVIEW","RECOVERY_RUN"))
            and not env.get("PRIOR_RUN") and not env.get("PRIOR_ARTIFACT")
            and (not env.get("RECOVERY_ARTIFACT") or re.fullmatch(r"[1-9][0-9]*",env["RECOVERY_ARTIFACT"])),
            "AUDIO_RECOVERY_SCOPE_DENIED")
    if not cleanup:
        _, digest = public_key(env.get("QA_AUDIO_RECIPIENT_PEM",""))
        neg.require(digest==env.get("QA_AUDIO_RECIPIENT_SHA"), "AUDIO_RECIPIENT_DRIFT")


def execution(env, minimum):
    facts = custody(env)
    value = comment(env,env.get("QA_AUDIO_REVIEW",""))
    lines(value,("QA-PARSER-EXCLUSIVE-WINDOW","MAIN-MERGE-FREEZE","QA-AUDIO-ONE-CASE-DIAGNOSTIC-APPROVED",
        "contract_sha256="+c.SHA,"contract_acceptance="+c.ACCEPTANCE,"release_sha="+env["EXPECTED_SHA"],
        "preflight_run="+env["PRIOR_RUN"],"preflight_artifact="+env["PRIOR_ARTIFACT"],"diagnostic_run_id="+c.RUN,
        "request_sha256="+c.fixture.REQUEST_SHA,"recipient_sha256="+env["QA_AUDIO_RECIPIENT_SHA"],
        "provider_review_comment="+env["QA_AUDIO_PROVIDER_REVIEW"],"provider_project="+facts["provider_project"],
        "provider_cap_inr="+facts["provider_cap_inr"],"upstream_attempt_limit=3","parser_invocation_limit=1",
        "capture=owner-encrypted","retention_hours=24","recipient_test_decryption=reviewed",
        "synthetic_only=true","gemini_only=true","provider_retention_reviewed=true","provider_controls_frozen=true"))
    if c.FRESH:
        marker = "QA-AUDIO-FRESH-WAV-V19-APPROVED" if c.V19 else "QA-AUDIO-FRESH-WAV-V14-APPROVED"
        lines(value,(marker,"parser_bundle="+c.PIN,
                     "billing_mode=free-tier-billing-disabled"))
    expiry,created = utc(field(value,"expires_at")),utc(value["created_at"])
    neg.require(created<=now()<expiry and expiry-created<=dt.timedelta(hours=1)
        and (expiry-now()).total_seconds()>=minimum, "AUDIO_EXECUTION_WINDOW_EXPIRED")
    return expiry


def github(env,path):
    neg.require(re.fullmatch(r"/repos/oasisbaklawa2006/oasis-supabase-core/actions/(?:runs|artifacts)/[1-9][0-9]*",path),
                "AUDIO_GITHUB_PATH_DENIED")
    token = env.get("GH_TOKEN","")
    neg.require(re.fullmatch(r"[A-Za-z0-9._~+/-]+=*",token), "AUDIO_GITHUB_TOKEN_REQUIRED")
    connection = http.client.HTTPSConnection("api.github.com",timeout=25)
    try:
        connection.request("GET",path,headers={"Authorization":"Bearer "+token,"Accept":"application/vnd.github+json",
                           "User-Agent":"oasis-audio-diagnostic"})
        response = connection.getresponse()
        raw = response.read(262145)
        neg.require(response.status==200 and len(raw)<=262144, "AUDIO_GITHUB_EVIDENCE_DENIED")
        return json.loads(raw)
    finally:
        connection.close()


def artifact(env,identity,run,name):
    neg.require(all(re.fullmatch(r"[1-9][0-9]*",value) for value in (identity,run)), "AUDIO_ARTIFACT_ID_INVALID")
    value = github(env,"/repos/oasisbaklawa2006/oasis-supabase-core/actions/artifacts/"+identity)
    neg.require(value.get("id")==int(identity) and value.get("expired") is False and value.get("workflow_run",{}).get("id")==int(run)
        and value.get("name")==name and type(value.get("size_in_bytes")) is int and 0<value["size_in_bytes"]<=65536,
        "AUDIO_ARTIFACT_PROVENANCE_INVALID")
    return value


def retention(env,identity,name):
    value = artifact(env,identity,env["GITHUB_RUN_ID"],name)
    created,expiry = utc(value["created_at"]),utc(value["expires_at"])
    neg.require(created<=now()<expiry and expiry-created<=dt.timedelta(hours=24), "AUDIO_RETENTION_UNENFORCED")
    return {"retention_hours":24,"artifact_id":value["id"],"created_at":value["created_at"],"expires_at":value["expires_at"]}
