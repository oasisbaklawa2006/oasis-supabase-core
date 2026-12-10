#!/usr/bin/env python3
"""Static security assertions for the Gate-4 QA Edge release workflow."""
from pathlib import Path
import runpy

ROOT = Path(__file__).resolve().parents[2]
workflow = ROOT / ".github/workflows/genie-qa-gate4-edge-release.yml"
text = workflow.read_text(encoding="utf-8")

required = (
    "workflow_dispatch:",
    "options: [preflight, deploy]",
    "default: preflight",
    "permissions:\n  contents: read\n  actions: read",
    "github.repository == 'oasisbaklawa2006/oasis-supabase-core' && github.ref == 'refs/heads/main'",
    "environment: genie-qa-bootstrap",
    "test \"$GITHUB_SHA\" = \"$EXPECTED_MAIN_SHA\"",
    "test \"$current_main\" = \"$EXPECTED_MAIN_SHA\"",
    "test \"$RELEASE_AUTHORIZATION\" = AUTHORIZE-GENIE-QA-GATE4-EDGE-DEPLOY",
    "test -z \"$RELEASE_AUTHORIZATION\"",
    "test \"$QA_PROJECT_REF\" = skhpmltfjgqitntkmclb",
    "denoland/setup-deno@ff4860f9d7236f320afa0f82b7e6457384805d05",
    '--output-dir "$RUNNER_TEMP/gate4-inert-overlay"',
    'rm -rf -- "$RUNNER_TEMP/gate4-candidate/supabase/functions/buyer-login-gateway"',
    'cp "$RUNNER_TEMP/gate4-inert-overlay/catalogue-ai-copy/index.ts"',
    'cp "$RUNNER_TEMP/gate4-inert-overlay/_shared/catalogueAiCopy.ts"',
    'GENIE_QA_GATE4_FUNCTION_ATTESTED=$fn',
    'cmp -s "$RUNNER_TEMP/gate4-stage-others-before.json" "$RUNNER_TEMP/gate4-stage-others-after.json"',
    "STUDIO_QA_REVIEWED_MAIN_BOUND",
    "STUDIO_QA_INERT_SOURCE_AND_JWT_PASS",
    "STUDIO_QA_INERT_FUNCTION_DEPLOYED_AND_ATTESTED",
    "AI_STUDIO_AI_ENABLED=false",
    "buyer-login-gateway payment-provider-create-session catalogue-media-promote catalogue-ai-copy",
    "msg91-otp",
    "msg91-session-bridge",
    "ai-order-parse",
    "cmp -s \"$RUNNER_TEMP/gate4-unrelated-before.json\" \"$RUNNER_TEMP/gate4-unrelated-after.json\"",
)
missing = [token for token in required if token not in text]
if missing:
    raise SystemExit("GATE4_QA_EDGE_WORKFLOW_DENIED: missing controls: " + ", ".join(missing))

for forbidden in (
    "tcxvcatsqqertcnycuop",
    "supabase functions delete",
    "length == 0",
    "functions list --project-ref",
):
    if forbidden in text:
        raise SystemExit(f"GATE4_QA_EDGE_WORKFLOW_DENIED: forbidden workflow content: {forbidden}")

deploy_step = text.split("      - name: Deploy four named QA functions and attest unchanged inventory", 1)[1]
loop = deploy_step.split("          for fn in buyer-login-gateway payment-provider-create-session catalogue-media-promote catalogue-ai-copy; do", 2)[2].split("          done", 1)[0]
if not (loop.index('functions deploy "$fn"') < loop.index('functions download "$fn"') < loop.index('gate4-stage-others-before.json') < loop.index('GENIE_QA_GATE4_FUNCTION_ATTESTED=$fn')):
    raise SystemExit("GATE4_QA_EDGE_WORKFLOW_DENIED: each function must be verified before the next deployment")
if text.index("denoland/setup-deno@") > text.index("deno test "):
    raise SystemExit("GATE4_QA_EDGE_WORKFLOW_DENIED: Deno must be installed before validation")
if text.count("if: inputs.mode == 'deploy'") != 1:
    raise SystemExit("GATE4_QA_EDGE_WORKFLOW_DENIED: deploy condition must be unique")
# Verify the executable policy with synthetic metadata, no provider credentials.
policy = runpy.run_path(str(ROOT / "scripts/genie-qa/gate4_secret_policy.py"))
validate, digest = policy["validate"], policy["digest"]
media = [{"name": policy["MEDIA"], "value": digest("fixture")}]
flag = policy["EASEBUZZ"][0]
def row(name, value):
    return {"name": name, "value": digest(value)}
def denied(rows, lane):
    try:
        validate(rows, lane)
    except ValueError:
        return
    raise SystemExit("GATE4_SECRET_POLICY_TEST_DENIED: expected refusal")
validate(media, "gate4a")
validate(media + [row(flag, "false")], "gate4a")
denied(media + [row(flag, "true")], "gate4a")
denied(media + [row(flag, "invalid")], "gate4a")
denied([], "gate4a")
denied(media + [row(flag, "true")], "gate4b")
all_enabled = media + [row(name, "true" if name == flag else "fixture") for name in policy["EASEBUZZ"]]
validate(all_enabled, "gate4b")
for name in policy["EASEBUZZ"]:
    denied([r for r in all_enabled if r["name"] != name], "gate4b")
denied(media + [row(flag, "false")] + all_enabled[2:], "gate4b")
denied(all_enabled + [row(flag, "true")], "gate4b")
denied(media + [{"name": flag, "value": "not-a-digest"}], "gate4a")
if text.count('python3 -I scripts/genie-qa/gate4_secret_policy.py "$RUNNER_TEMP/gate4-secrets-names.json" "$GATE4_LANE"') != 3:
    raise SystemExit("GATE4_SECRET_POLICY_DENIED: missing preflight/pre-deploy/post-deploy check")

# A secret write may advance revisions, but never source, identity or JWT.
secret_write = text.index('supabase secrets set AI_STUDIO_AI_ENABLED=false')
identity_check = text.index('GATE4_SECRET_UPDATE_CHANGED_FUNCTION_IDENTITY_OR_SOURCE')
version_check = text.index('GATE4_SECRET_UPDATE_VERSION_REGRESSION')
rebaseline = text.index('cp "$RUNNER_TEMP/gate4-after-secret.json" "$RUNNER_TEMP/gate4-functions-before.json"')
first_deploy = text.index('supabase --workdir "$release_dir" functions deploy')
if not secret_write < identity_check < version_check < rebaseline < first_deploy:
    raise SystemExit("GATE4_QA_EDGE_WORKFLOW_DENIED: unsafe post-secret inventory baseline")
# jq's pipe binds loosest, so "unique|length == length" compares the deduplicated array with itself and always
# passes. The unique count must be parenthesised so duplicate function slugs are actually rejected.
if "unique|length == length" in text:
    raise SystemExit("GATE4_QA_EDGE_WORKFLOW_DENIED: duplicate-slug check compares the unique array with itself")
if text.count("((map(.slug)|unique|length) == length)") != 2:
    raise SystemExit("GATE4_QA_EDGE_WORKFLOW_DENIED: both inventory validations must reject duplicate slugs")
for token in (
    '{id,slug,status,verify_jwt,ezbr_sha256}',
    '(.ezbr_sha256|test("^[a-f0-9]{64}$"))',
    'GATE4_SOURCE_MANIFEST_MISMATCH=$fn',
    'GATE4_FUNCTION_METADATA_MISMATCH=$fn',
    'GATE4_UNRELATED_FUNCTION_CHANGED_AFTER=$fn',
    'GATE4_UNRELATED_FUNCTION_FINAL_MISMATCH',
    'GENIE_QA_GATE4_POST_SECRET_INVENTORY_VERIFIED',
):
    if token not in text:
        raise SystemExit("GATE4_QA_EDGE_WORKFLOW_DENIED: missing post-secret control: " + token)
print("GATE4_QA_EDGE_WORKFLOW_BOUNDARIES_PASS")
