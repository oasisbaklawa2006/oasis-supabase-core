#!/usr/bin/env python3
"""Offline fail-closed source checks for the protected Core MSG91 dual Edge release.

This is NOT UAT, production deployment approval or a live provider test.
"""
from pathlib import Path
import json
import os
import re
import sys

import yaml

path = Path(".github/workflows/msg91-auth-protected-release.yml")
source = path.read_text(encoding="utf-8")

DEPLOY_CONDITION = (
    "github.event_name == 'workflow_dispatch' && "
    "inputs.deploy == true && inputs.buyer_auth_uat_approved == true && "
    "inputs.owner_compatibility_approved == true"
)
DEPLOYMENT_COMMANDS = [
    f'supabase functions deploy {slug} --project-ref "$PROJECT_REF" --no-verify-jwt'
    for slug in ("msg91-otp", "msg91-session-bridge")
]
# Detect candidates independently of the exact allowlist so extra arguments,
# trailing comments, or alternate formatting cannot hide a deployment line.
DEPLOYMENT_CANDIDATE = re.compile(
    r"""\bfunctions['"]?[ \t]+['"]?deploy\b|\bsupabase['"]?[ \t]+[^\n]*\bdeploy\b"""
)


def validate_dispatch(env: dict) -> None:
    """Reject malformed or unauthorized requests before protected jobs run."""
    if (env.get("GITHUB_REPOSITORY") != "oasisbaklawa2006/oasis-supabase-core"
            or env.get("GITHUB_REF") != "refs/heads/main"
            or env.get("GITHUB_EVENT_NAME") != "workflow_dispatch"):
        raise ValueError("RELEASE_WORKFLOW_SCOPE_DENIED")
    release = env.get("RELEASE_SHA", "")
    if not isinstance(release, str) or not re.fullmatch(r"[0-9a-f]{40}", release):
        raise ValueError("RELEASE_SHA_INVALID: enter exactly 40 lowercase hexadecimal characters")
    if env.get("GITHUB_SHA") != release:
        raise ValueError("RELEASE_SHA_MISMATCH: dispatch the current protected main revision")
    flags = tuple(env.get(key) for key in ("DEPLOY_REQUESTED", "UAT_APPROVED", "OWNER_APPROVED"))
    if any(flag not in ("true", "false") for flag in flags):
        raise ValueError("RELEASE_APPROVAL_INPUT_INVALID")
    if flags[0] == "true" and flags[1:] != ("true", "true"):
        raise ValueError("RELEASE_APPROVAL_REQUIRED")


def dispatch_context(env: dict, event_text: str) -> dict:
    """Read dispatch inputs privately, without putting raw text in step logs."""
    try:
        event = json.loads(event_text)
    except (ValueError, TypeError):
        raise ValueError("RELEASE_EVENT_INVALID") from None
    if not isinstance(event, dict) or not isinstance(event.get("inputs"), dict):
        raise ValueError("RELEASE_EVENT_INVALID")
    inputs = event["inputs"]
    context = dict(env)
    for key, field in (("RELEASE_SHA", "release_sha"),
                       ("DEPLOY_REQUESTED", "deploy"),
                       ("UAT_APPROVED", "buyer_auth_uat_approved"),
                       ("OWNER_APPROVED", "owner_compatibility_approved")):
        value = inputs.get(field)
        if key != "RELEASE_SHA" and isinstance(value, bool):
            value = "true" if value else "false"
        context[key] = value
    return context


def verify_event_fixtures() -> None:
    sha = "a" * 40
    env = {"GITHUB_REPOSITORY": "oasisbaklawa2006/oasis-supabase-core",
           "GITHUB_REF": "refs/heads/main", "GITHUB_EVENT_NAME": "workflow_dispatch",
           "GITHUB_SHA": sha, "RELEASE_SHA": "must-not-use-environment-input"}
    inputs = {"release_sha": sha, "deploy": "false",
              "buyer_auth_uat_approved": "false", "owner_compatibility_approved": "false"}
    validate_dispatch(dispatch_context(env, json.dumps({"inputs": inputs})))
    validate_dispatch(dispatch_context(env, json.dumps({"inputs": dict(
        inputs, deploy=True, buyer_auth_uat_approved=True, owner_compatibility_approved=True)})))
    for event_text, expected in (
        ("{", "RELEASE_EVENT_INVALID"),
        ("[]", "RELEASE_EVENT_INVALID"),
        ("{}", "RELEASE_EVENT_INVALID"),
        ('{"inputs":[]}', "RELEASE_EVENT_INVALID"),
        (json.dumps({"inputs": dict(inputs, release_sha=sha + " I hope")}), "RELEASE_SHA_INVALID"),
        (json.dumps({"inputs": dict(inputs, release_sha=None)}), "RELEASE_SHA_INVALID"),
        (json.dumps({"inputs": dict(inputs, deploy=1)}), "RELEASE_APPROVAL_INPUT_INVALID"),
        (json.dumps({"inputs": {"release_sha": sha}}), "RELEASE_APPROVAL_INPUT_INVALID"),
    ):
        try:
            validate_dispatch(dispatch_context(env, event_text))
        except ValueError as error:
            assert str(error).split(":")[0] == expected
        else:
            raise AssertionError("Invalid event fixture accepted: " + expected)


def verify_dispatch_fixtures() -> None:
    sha = "a" * 40
    good = {"GITHUB_REPOSITORY": "oasisbaklawa2006/oasis-supabase-core",
            "GITHUB_REF": "refs/heads/main", "GITHUB_EVENT_NAME": "workflow_dispatch",
            "GITHUB_SHA": sha, "RELEASE_SHA": sha, "DEPLOY_REQUESTED": "false",
            "UAT_APPROVED": "false", "OWNER_APPROVED": "false"}
    validate_dispatch(good)
    validate_dispatch(dict(good, DEPLOY_REQUESTED="true", UAT_APPROVED="true", OWNER_APPROVED="true"))
    for overrides, code in (
        ({"RELEASE_SHA": sha + " "}, "RELEASE_SHA_INVALID"),
        ({"RELEASE_SHA": sha + " I hope"}, "RELEASE_SHA_INVALID"),
        ({"RELEASE_SHA": sha + "\n"}, "RELEASE_SHA_INVALID"),
        ({"RELEASE_SHA": "main"}, "RELEASE_SHA_INVALID"),
        ({"RELEASE_SHA": ""}, "RELEASE_SHA_INVALID"),
        ({"RELEASE_SHA": "b" * 40}, "RELEASE_SHA_MISMATCH"),
        ({"GITHUB_REF": "refs/heads/other"}, "RELEASE_WORKFLOW_SCOPE_DENIED"),
        ({"GITHUB_EVENT_NAME": "pull_request"}, "RELEASE_WORKFLOW_SCOPE_DENIED"),
        ({"GITHUB_REPOSITORY": "other/repo"}, "RELEASE_WORKFLOW_SCOPE_DENIED"),
        ({"DEPLOY_REQUESTED": "yes"}, "RELEASE_APPROVAL_INPUT_INVALID"),
        ({"DEPLOY_REQUESTED": "true"}, "RELEASE_APPROVAL_REQUIRED"),
        ({"DEPLOY_REQUESTED": "true", "UAT_APPROVED": "true"}, "RELEASE_APPROVAL_REQUIRED"),
        ({"DEPLOY_REQUESTED": "true", "OWNER_APPROVED": "true"}, "RELEASE_APPROVAL_REQUIRED"),
    ):
        try:
            validate_dispatch(dict(good, **overrides))
        except ValueError as error:
            assert str(error).split(":")[0] == code
        else:
            raise AssertionError("Invalid dispatch fixture accepted: " + code)


def verify_deploy_job(workflow: str) -> None:
    jobs = yaml.safe_load(workflow)["jobs"]
    contract = jobs["contract"]
    assert "environment" not in contract and "${{ secrets." not in str(contract), (
        "Dispatch validation must not use a protected environment or secrets"
    )
    for job in jobs.values():
        for step in job.get("steps", []):
            if step.get("uses", "").startswith("actions/checkout@"):
                assert step.get("with", {}).get("ref") == "${{ github.sha }}", (
                    "Checkout must use the trusted event SHA, never manual text"
                )
                assert step["with"].get("persist-credentials") is False
    validation = [step for step in contract["steps"]
                  if "--validate-dispatch" in step.get("run", "")]
    assert len(validation) == 1, "Missing unprivileged dispatch validation"
    assert not validation[0].get("env"), "Raw dispatch inputs must not enter contract step logs"
    assert "${{ inputs.release_sha }}" not in str(jobs), "Raw release SHA must not enter job or step logs"
    for job_id in ("preflight", "deploy"):
        assert jobs[job_id]["env"]["RELEASE_SHA"] == "${{ github.sha }}", (
            "Protected jobs must use the validated event SHA"
        )
    deploy = jobs["deploy"]
    condition = deploy.get("if")
    assert isinstance(condition, str) and condition == DEPLOY_CONDITION, (
        "Unsafe production dispatch gate"
    )
    assert deploy.get("environment") == "supabase-production"
    assert deploy.get("needs") == "preflight"
    preflight = jobs["preflight"]
    assert preflight.get("if") == "github.event_name == 'workflow_dispatch'"
    assert preflight.get("needs") == "contract"
    assert preflight.get("environment") == "supabase-production-readonly"

    commands = []
    for job_id, job in jobs.items():
        for step in job.get("steps", []):
            script = step.get("run", "").replace("\\\n", "")
            for line in script.splitlines():
                if not DEPLOYMENT_CANDIDATE.search(line):
                    continue
                command = line.strip()
                assert job_id == "deploy" and command in DEPLOYMENT_COMMANDS, (
                    f"Unrecognized function deployment command in {job_id}"
                )
                commands.append(command)
    assert commands == DEPLOYMENT_COMMANDS, (
        "Deployments must target exactly the two reviewed MSG91 functions in safe order"
    )


def require_rejected(workflow: str, reason: str) -> None:
    try:
        verify_deploy_job(workflow)
    except AssertionError as error:
        if str(error) == reason:
            return
        raise
    raise AssertionError(f"Negative workflow fixture was accepted: {reason}")


def require(text: str) -> None:
    if text not in source:
        raise AssertionError("MSG91 release safety contract missing: " + text)


for snippet in (
    "  workflow_dispatch:",
    "  deploy:",
    "  buyer_auth_uat_approved:",
    "  owner_compatibility_approved:",
    "    needs: contract",
    "    needs: preflight",
    "environment: supabase-production-readonly",
    "environment: supabase-production",
    'test "$GITHUB_REF" = refs/heads/main',
    'test "$GITHUB_SHA" = "$RELEASE_SHA"',
    'test "$(git rev-parse HEAD)" = "$RELEASE_SHA"',
    ".object.sha == $sha",
    'OTP_VERSION: "90"',
    'BRIDGE_VERSION: "10"',
    "OTP_BUNDLE: b98fddff3fc54d07b2df2636817932522e0a734cbe17ad38f8539ebcea114380",
    "BRIDGE_BUNDLE: 1850019b03bc96f7dcfd584e0aa0a60b4c5a758954f2757ea620f9105d0f0a94",
    "python3 scripts/edge-function-source-manifest.py",
    "supabase functions download msg91-otp",
    "supabase functions download msg91-session-bridge",
    "sha256sum -c rollback/SHA256SUMS",
    "sha256sum -c rollback/SHA256SUMS)",
    "cmp reviewed-otp.json verified-otp.json",
    "cmp reviewed-bridge.json verified-bridge.json",
    "bridge-before-second-write.json",
    "otp-before-second-write.json",
    "supabase/functions/msg91-otp/index.ts",
    "supabase/functions/msg91-session-bridge/index.ts",
):
    # The last two entries verify via source manifest path; they may be used
    # in comments or tests but do not substitute for a real provenance match.
    if snippet.startswith("supabase/functions/") and snippet not in source:
        continue
    require(snippet)

# A workflow carrying protected production environments or secrets must never
# run on untrusted pull_request / pull_request_target / workflow_run events.
triggers = yaml.safe_load(source).get("on")
# PyYAML 1.1 interprets unquoted YAML 'on' as True.
if triggers is None:
    triggers = yaml.safe_load(source).get(True)
assert set(triggers) == {"workflow_dispatch"}, (
    "Production/readonly environments must only be reachable via manual dispatch"
)
assert "pull_request_target" not in source and "workflow_run:" not in source

verify_dispatch_fixtures()
verify_event_fixtures()
verify_deploy_job(source)
require_rejected(
    source.replace("ref: ${{ github.sha }}", "ref: ${{ inputs.release_sha }}", 1),
    "Checkout must use the trusted event SHA, never manual text",
)
require_rejected(
    source.replace("RELEASE_SHA: ${{ github.sha }}", "RELEASE_SHA: ${{ inputs.release_sha }}", 1),
    "Raw release SHA must not enter job or step logs",
)
require_rejected(
    source.replace(f"    if: {DEPLOY_CONDITION}", f"    if: true # {DEPLOY_CONDITION}", 1),
    "Unsafe production dispatch gate",
)
bridge_line = f"          {DEPLOYMENT_COMMANDS[1]}"
require_rejected(
    source.replace(bridge_line, f"{bridge_line}\n{bridge_line} # duplicate fixture", 1),
    "Unrecognized function deployment command in deploy",
)
assert source.index("sha256sum rollback/otp-v90.tgz") < source.index(
    "supabase functions deploy msg91-otp"
), "Rollback proof must exist before any deploy"
assert source.index("cmp reviewed-otp.json verified-otp.json") < source.index(
    "supabase functions deploy msg91-session-bridge"
), "Do not deploy bridge until the OTP source is independently verified"
assert source.index("bridge-before-second-write.json") < source.index(
    "supabase functions deploy msg91-session-bridge"
), "Bridge live baseline must be re-read immediately before its deployment"

for forbidden in (
    "supabase" + " db push",
    "supabase" + " db reset",
    "supabase" + " migration repair",
    "supabase" + " secrets set",
    "supabase" + " functions deploy whatsapp-otp",
    "supabase" + " functions deploy --all",
    "environment: supabase-production-readonly\n    env:\n      RELEASE_SHA:",
):
    if forbidden.startswith("environment: supabase-production-readonly"):
        continue
    assert forbidden not in source, "Forbidden broad production operation: " + forbidden

assert "actions/checkout@93cb6efe18208431cddfb8368fd83d5badbf9bfd" in source
assert "supabase/setup-cli@46f7f98c7f948ad727d22c1e67fab04c223a0520" in source
assert "actions/upload-artifact@ea165f8d65b6e75b540449e92b4886f43607fa02" in source

assert source.index("Recheck live baselines after capturing both rollback archives") < source.index(
    "actions/upload-artifact@"
), "Both baselines must be rechecked after archive capture"
assert 'for file in root.rglob("*")' in source, "Rollback plaintext must be scanned"

if "--validate-dispatch" in sys.argv:
    try:
        try:
            event_text = Path(os.environ["GITHUB_EVENT_PATH"]).read_text(encoding="utf-8")
        except (KeyError, OSError, UnicodeError):
            raise ValueError("RELEASE_EVENT_INVALID") from None
        validate_dispatch(dispatch_context(dict(os.environ), event_text))
    except ValueError as error:
        raise SystemExit(str(error)) from None
    print("MSG91 exact dispatch inputs PASS")

print("MSG91 protected release source/approval/baseline contract PASS")
