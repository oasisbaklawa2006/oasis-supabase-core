"""Offline parsed workflow boundary checks, including reviewed shell bodies."""
import hashlib
from negative_http_transport import require
import parser_audio_diagnostic_contract as c

CHECKOUT="actions/checkout@93cb6efe18208431cddfb8368fd83d5badbf9bfd"
DOWNLOAD="actions/download-artifact@d3f86a106a0bac45b974a628896c90dbdf5c8093"
UPLOAD="actions/upload-artifact@ea165f8d65b6e75b540449e92b4886f43607fa02"
RUNS={0:"28af54ba4f403c8d7068ec17cb88d16538862640219600b7b4021839107f9028",
    1:"2db1fb1ed8f9329598bdee6e54bcfd6efbbe10098e1a011fb3455fbc6bcd1a83",
    3:"67b3f520d30dd6d8a77268e88f91e4924f14045672b87fa53014a1dcc4535054",
    7:"e4c26a43c18b6e8c8bdbcf248dbf36bf745950f6cac46523022c26f97f4ea248",
    9:"6a145a3273b41da8b42f49f7cfdface285dbb45505bb9ac6b50318ddf0145338",
    11:"016f443e6e1e530a788d946dabb6e42d9316650c5bdd6e13d0885dc76594f9ee",
    14:"57765085cdac9eccbc61c0f83faac6a66ec424395d878c14e0b3fb00a073d68b",
    15:"a636cd4a335b87d1d9a9de5e4693981f31d7ba5eb3d2bc49be91a5e6691ee1f6",
    16:"57765085cdac9eccbc61c0f83faac6a66ec424395d878c14e0b3fb00a073d68b",
    18:"d6ebdd3092272434033db1a7e86dbc62ec3b1528e7a78c01a0cf25e9170b0d04",
    20:"3ef3185746cf3f4b6f03ba763c38931295b201152e5920d3da959bfad4e5987b"}


def expr(value):
    return "${{ "+value+" }}"


def validate(w):
    def check(value):
        require(value,"AUDIO_WORKFLOW_BOUNDARY_DENIED")
    check(set(w)<={"name","run-name","on",True,"permissions","concurrency","jobs"})
    events=w.get("on",w.get(True))
    check(isinstance(events,dict) and set(events)=={"workflow_dispatch"})
    inputs=events["workflow_dispatch"]["inputs"]
    check(set(inputs)=={"release_sha","mode","authorization","provider_review_comment_id","independent_review_comment_id",
        "approved_preflight_run_id","approved_preflight_artifact_id","recovery_run_id","recovery_revocation_artifact_id"})
    check(inputs["mode"]["type"]=="choice" and inputs["mode"]["options"]==["preflight","diagnose","recover"]
        and inputs["mode"]["default"]=="preflight" and inputs["mode"]["required"] is True and inputs["release_sha"]["required"] is True)
    check(all(inputs[k].get("default","")=="" for k in inputs if k not in ("mode","release_sha")))
    check(w["run-name"]=="QA audio "+expr("inputs.mode"))
    check(w["permissions"]=={"contents":"read","actions":"read","issues":"read"})
    check(w["concurrency"]=={"group":"genie-qa-msg91-edge-commission","cancel-in-progress":False})
    check(set(w["jobs"])=={"diagnostic"})
    job=w["jobs"]["diagnostic"]
    check(set(job)=={"if","environment","runs-on","timeout-minutes","env","steps"})
    check(job["if"]=="github.repository == 'oasisbaklawa2006/oasis-supabase-core' && github.ref == 'refs/heads/main' && github.actor == 'oasisbaklawa2006'"
        and job["environment"]=="genie-qa-bootstrap" and job["runs-on"]=="ubuntu-24.04" and job["timeout-minutes"]==90)
    bindings={"EXPECTED_SHA":"release_sha","QA_AUDIO_MODE":"mode","QA_AUTHORIZATION":"authorization",
        "QA_AUDIO_REVIEW":"independent_review_comment_id","QA_AUDIO_PROVIDER_REVIEW":"provider_review_comment_id",
        "PRIOR_RUN":"approved_preflight_run_id","PRIOR_ARTIFACT":"approved_preflight_artifact_id",
        "RECOVERY_RUN":"recovery_run_id","RECOVERY_ARTIFACT":"recovery_revocation_artifact_id"}
    variables={"QA_AUDIO_RECIPIENT_PEM":"GENIE_QA_AUDIO_DIAGNOSTIC_RECIPIENT_PUBLIC_KEY",
        "QA_AUDIO_RECIPIENT_SHA":"GENIE_QA_AUDIO_DIAGNOSTIC_RECIPIENT_SHA256",
        "QA_APPROVED_AUDIO_PARSER_BUNDLE":"GENIE_QA_AUDIO_DIAGNOSTIC_PARSER_BUNDLE",
        "QA_APPROVED_CREDENTIAL_TAG":"GENIE_QA_APPROVED_CREDENTIAL_TAG","QA_WINDOW_APPROVER":"GENIE_QA_WINDOW_APPROVER",
        "APPROVAL_REFERENCE":"GENIE_QA_GEMINI_APPROVAL_REFERENCE","QA_GEMINI_APPROVAL_REFERENCE":"GENIE_QA_GEMINI_APPROVAL_REFERENCE"}
    check(job["env"]=={**{k:expr("inputs."+v) for k,v in bindings.items()},**{k:expr("vars."+v) for k,v in variables.items()},
        "QA_SMOKE_RUN_ID":c.RUN})
    steps=job["steps"]
    check(len(steps)==21)
    conditions={4:"inputs.mode != 'recover'",5:"inputs.mode == 'diagnose'",
        6:"inputs.mode == 'recover' && inputs.recovery_revocation_artifact_id != ''",7:"inputs.mode != 'recover'",
        8:"inputs.mode != 'recover'",9:"inputs.mode == 'diagnose'",10:"inputs.mode == 'diagnose'",11:"inputs.mode != 'recover'",
        12:"inputs.mode == 'preflight'",13:"inputs.mode == 'diagnose'",14:"inputs.mode == 'diagnose'",15:"inputs.mode == 'diagnose'",
        16:"always() && inputs.mode == 'diagnose' && (steps.prepare.outcome == 'success' || steps.prepare.outcome == 'failure' || steps.prepare.outcome == 'cancelled')",
        17:"always() && inputs.mode == 'diagnose' && steps.probe.outcome == 'success'",
        18:"always() && inputs.mode == 'diagnose' && steps.encrypted.outputs.artifact-id != ''",
        19:"inputs.mode == 'diagnose'",20:"inputs.mode == 'recover'"}
    ids={8:"retention",11:"prepare",13:"revocation",14:"activate",15:"probe",16:"finalize",17:"encrypted"}
    budgets=[1,3,2,5,2,2,2,1,2,1,2,16,2,2,11,8,11,2,2,2,11]
    for i,s in enumerate(steps):
        check(set(s)<={"name","id","if","env","run","uses","with","timeout-minutes"} and s.get("if")==conditions.get(i) and s.get("id")==ids.get(i) and s.get("timeout-minutes")==budgets[i])
        if i in RUNS:
            check("uses" not in s and hashlib.sha256(s.get("run","").encode()).hexdigest()==RUNS[i])
        else:
            check("run" not in s and s.get("uses") in (CHECKOUT,DOWNLOAD,UPLOAD))
    check(steps[2]["with"]=={"ref":expr("github.sha"),"persist-credentials":False} and steps[2]["uses"]==CHECKOUT)
    for i,artifact,run,directory in ((4,"15857093375","47368799420","reviewed-audio-fixture"),
        (5,expr("inputs.approved_preflight_artifact_id"),expr("inputs.approved_preflight_run_id"),"prior-audio"),
        (6,expr("inputs.recovery_revocation_artifact_id"),expr("inputs.recovery_run_id"),"recovery-audio")):
        check(steps[i]["uses"]==DOWNLOAD and steps[i]["with"]=={"artifact-ids":artifact,"run-id":run,
            "github-token":expr("github.token"),"path":expr("runner.temp")+"/"+directory,"merge-multiple":True})
    artifacts={8:("retention","qa-audio-retention.json",1),10:("intent","qa-audio-intent.json",30),
        13:("revocation","qa-audio-revocation.json",30),17:("encrypted","qa-audio-result.enc.json",1),19:("final","qa-audio-final.json",30)}
    for i,(kind,file,days) in artifacts.items():
        path=expr("runner.temp")+"/"+file
        if i==19:
            path+="\n"+expr("runner.temp")+"/qa-audio-artifact-retention.json\n"
        check(steps[i]["uses"]==UPLOAD and steps[i]["with"]=={"name":"genie-qa-audio-"+kind+"-"+expr("github.run_id"),
            "path":path,"retention-days":days,"if-no-files-found":"error"})
    check(steps[12]["uses"]==UPLOAD and steps[12]["with"]=={"name":"genie-qa-audio-preflight-"+expr("inputs.release_sha")+"-"+expr("github.run_id"),
        "path":expr("runner.temp")+"/preflight.json","retention-days":7,"if-no-files-found":"error"})
    privileged={"GH_TOKEN":expr("github.token"),"SUPABASE_ACCESS_TOKEN":expr("secrets.GENIE_QA_PARSER_MANAGEMENT_TOKEN"),
        "QA_DATABASE_URL":expr("secrets.GENIE_QA_DATABASE_URL"),"QA_CA_CERT_PEM":expr("secrets.GENIE_QA_CA_CERT_PEM"),
        "QA_GEMINI_APPROVED_DIGEST":expr("secrets.GENIE_QA_GEMINI_APPROVED_DIGEST"),
        "QA_CREDENTIAL_TAG_KEY":expr("secrets.GENIE_QA_CREDENTIAL_TAG_KEY"),
        "QA_SMOKE_SERVICE_ROLE_JWT":expr("secrets.GENIE_QA_SMOKE_SERVICE_ROLE_JWT"),
        "QA_PUBLISHABLE_KEY":expr("secrets.GENIE_QA_TRANSPORT_PUBLISHABLE_KEY")}
    fixture_env={"QA_SYNTHETIC_FIXTURE_DIR":expr("runner.temp")+"/reviewed-audio-fixture"}
    expected_env={1:{"GH_TOKEN":expr("github.token")},11:{**privileged,**fixture_env,"QA_AUDIO_PHASE":"prepare",
        "QA_SMOKE_SERVICE_ROLE_JWT":expr("inputs.mode == 'diagnose' && secrets.GENIE_QA_SMOKE_SERVICE_ROLE_JWT || ''"),
        "QA_AUDIO_RETENTION_ARTIFACT":expr("steps.retention.outputs.artifact-id")},
        14:{**privileged,**fixture_env,"QA_AUDIO_PHASE":"activate","QA_AUDIO_RETENTION_ARTIFACT":expr("steps.retention.outputs.artifact-id"),
            "QA_AUDIO_REVOCATION_ARTIFACT":expr("steps.revocation.outputs.artifact-id")},
        15:{**fixture_env,"QA_PUBLISHABLE_KEY":privileged["QA_PUBLISHABLE_KEY"]},
        16:{**privileged,"QA_AUDIO_PHASE":"finalize","QA_AUDIO_PROBE_OUTCOME":expr("steps.probe.outcome")},
        18:{"GH_TOKEN":expr("github.token"),"QA_AUDIO_OUTPUT_ARTIFACT":expr("steps.encrypted.outputs.artifact-id")},20:privileged}
    check(all(s.get("env",{})==expected_env.get(i,{}) for i,s in enumerate(steps)))
