"""Offline parsed-workflow guard for the new privileged QA route.

Reviewed shell bodies are pinned too: adding a matching guard string must not
allow an extra command, failure suppression or unreviewed write route.
"""
import hashlib
from negative_http_transport import require

RUNS = {
    "Record bounded job start": "29eead06edc4e4970a6556f0fd1acd2dba95ff5520164bfcf3fc232e55d0655a",
    "Bind protected source and successful immutable preflight evidence": "4be88e5527ee27db7a91c06dc0faf2e92051c943a6ec54ffc20b6f62450609d7",
    "Install bounded PostgreSQL driver without credentials": "4738b3baa7fff513cda94cb7f2ee18d0c98744e116c630b58bf9e086ad52fd77",
    "Preserve durable possible-write intent before apply": "94c0afc83ac345f7130fe286590e1539fa6d83d5d0123395938b04aa92d638d2",
    "Read-only preflight or independently authorized empty-authority apply": "27598608e681eed5b5986f945860ba09e3c6628bd26c1fff2719f5d5aee2140f",
}
CHECKOUT = "actions/checkout@93cb6efe18208431cddfb8368fd83d5badbf9bfd"
DOWNLOAD = "actions/download-artifact@d3f86a106a0bac45b974a628896c90dbdf5c8093"
UPLOAD = "actions/upload-artifact@ea165f8d65b6e75b540449e92b4886f43607fa02"


def expression(value):
    return "${{ " + value + " }}"


def validate(workflow):
    def check(condition):
        require(condition, "QA_FOLLOWUP_WORKFLOW_DENIED")
    check(set(workflow) <= {"name", "on", True, "permissions", "concurrency", "jobs"})
    events = workflow.get("on", workflow.get(True))
    check(isinstance(events, dict) and set(events) == {"workflow_dispatch"})
    inputs = events["workflow_dispatch"]["inputs"]
    check(set(inputs) == {"release_sha", "apply", "authorization", "approved_preflight_run_id",
                          "approved_preflight_artifact_id", "independent_review_comment_id"})
    check(inputs["apply"].get("default") is False and inputs["apply"]["type"] == "boolean"
          and inputs["apply"]["required"] is True and inputs["release_sha"]["required"] is True)
    check(all(inputs[key].get("default", "") == "" for key in inputs if key not in ("apply", "release_sha")))
    check(workflow["permissions"] == {"contents": "read", "actions": "read", "issues": "read"})
    check(workflow["concurrency"] == {"group": "genie-qa-msg91-edge-commission", "cancel-in-progress": False})
    check(set(workflow["jobs"]) == {"followup-authority"})
    job = workflow["jobs"]["followup-authority"]
    check(set(job) == {"if", "runs-on", "timeout-minutes", "environment", "env", "steps"})
    check(job["if"] == "github.repository == 'oasisbaklawa2006/oasis-supabase-core' && github.ref == 'refs/heads/main'"
          and job["environment"] == "genie-qa-bootstrap" and job["runs-on"] == "ubuntu-24.04"
          and job["timeout-minutes"] == 20)
    bindings = {"EXPECTED_SHA": "release_sha", "QA_FOLLOWUP_APPLY": "apply", "QA_AUTHORIZATION": "authorization",
                "PRIOR_RUN": "approved_preflight_run_id", "PRIOR_ARTIFACT": "approved_preflight_artifact_id",
                "WINDOW_REFERENCE": "independent_review_comment_id"}
    check(job["env"] == {**{k: expression("inputs." + v) for k, v in bindings.items()}, "QA_REF": "skhpmltfjgqitntkmclb"})
    steps = job["steps"]
    order = list(RUNS)
    check(len(steps) == 10)
    check([s["name"] for s in steps if "run" in s] == order)
    for step in steps:
        check(set(step) <= {"name", "if", "run", "env", "uses", "with"})
        check(("run" in step) != ("uses" in step))
        if "run" in step:
            check(step.get("name") in RUNS and hashlib.sha256(step["run"].encode()).hexdigest() == RUNS[step["name"]])
        else:
            check(step["uses"] in (CHECKOUT, DOWNLOAD, UPLOAD))
    # Fixed order is essential: an uploaded possible-write intent precedes the
    # privileged step, and no downloaded data is ever interpreted as SQL.
    check(steps[2] == {"uses": CHECKOUT, "with": {"ref": expression("github.sha"), "persist-credentials": False}})
    check(steps[4] == {"name": "Retrieve independently reviewed prior preflight", "if": "inputs.apply == true",
                      "uses": DOWNLOAD, "with": {"artifact-ids": expression("inputs.approved_preflight_artifact_id"),
                      "run-id": expression("inputs.approved_preflight_run_id"), "github-token": expression("github.token"),
                      "path": expression("runner.temp") + "/prior-followup", "merge-multiple": True}})
    check(steps[5]["if"] == steps[6]["if"] == "inputs.apply == true" and steps[6]["uses"] == UPLOAD)
    check(steps[6]["with"] == {"name": "genie-qa-followup-intent-" + expression("github.run_id") + "-" + expression("github.run_attempt"),
                             "path": expression("runner.temp") + "/qa-followup-intent.json", "if-no-files-found": "error", "retention-days": 30})
    check([s.get("name") for s in (steps[0], steps[1], steps[3], steps[5], steps[7])] == order)
    check(all("if" not in steps[i] for i in (0, 1, 2, 3, 7)))
    check(all("env" not in steps[i] for i in (0, 2, 3, 4, 5, 6, 8, 9)))
    secrets = {"QA_DATABASE_URL": expression("secrets.GENIE_QA_DATABASE_URL"),
               "QA_CA_CERT_PEM": expression("secrets.GENIE_QA_CA_CERT_PEM"),
               "SUPABASE_ACCESS_TOKEN": expression("secrets.GENIE_QA_PARSER_MANAGEMENT_TOKEN"),
               "QA_GEMINI_APPROVED_DIGEST": expression("secrets.GENIE_QA_GEMINI_APPROVED_DIGEST"),
               "QA_CREDENTIAL_TAG_KEY": expression("secrets.GENIE_QA_CREDENTIAL_TAG_KEY")}
    variables = {"QA_GEMINI_APPROVAL_REFERENCE": "GENIE_QA_GEMINI_APPROVAL_REFERENCE", "APPROVAL_REFERENCE": "GENIE_QA_GEMINI_APPROVAL_REFERENCE",
                 "QA_APPROVED_CREDENTIAL_TAG": "GENIE_QA_APPROVED_CREDENTIAL_TAG", "QA_APPROVED_PARSER_BUNDLE": "GENIE_QA_APPROVED_PARSER_BUNDLE",
                 "QA_WINDOW_APPROVER": "GENIE_QA_WINDOW_APPROVER"}
    check(steps[1]["env"] == {"GH_TOKEN": expression("github.token")})
    check(steps[7]["env"] == {"GH_TOKEN": expression("github.token"), **secrets,
                             **{k: expression("vars." + v) for k, v in variables.items()}})
    for step, mode, name, filename, days in (
            (steps[8], "false", "genie-qa-followup-preflight-" + expression("inputs.release_sha") + "-" + expression("github.run_id"), "preflight.json", 7),
            (steps[9], "true", "genie-qa-followup-applied-" + expression("github.run_id") + "-" + expression("github.run_attempt"), "apply-result.json", 30)):
        check(step["if"] == "inputs.apply == " + mode and step["uses"] == UPLOAD)
        check(step["with"] == {"name": name, "path": expression("runner.temp") + "/followup-output/" + filename,
                               "if-no-files-found": "error", "retention-days": days})
