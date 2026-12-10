#!/usr/bin/env python3
"""Static security assertions for the Gate-4 QA Edge release workflow."""
from pathlib import Path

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
    "supabase db push",
    "supabase migration",
    "length == 0",
    "functions list --project-ref",
):
    if forbidden in text:
        raise SystemExit(f"GATE4_QA_EDGE_WORKFLOW_DENIED: forbidden workflow content: {forbidden}")

if text.count("if: inputs.mode == 'deploy'") != 1:
    raise SystemExit("GATE4_QA_EDGE_WORKFLOW_DENIED: deploy condition must be unique")
print("GATE4_QA_EDGE_WORKFLOW_BOUNDARIES_PASS")
