#!/usr/bin/env bash
# Emit edge governance path scope for the current PR diff.
# Usage: detect-pr-edge-governance-paths.sh [base_ref] [static|runtime|any]
set -euo pipefail

base_ref="${1:-main}"
scope="${2:-any}"

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "detect-pr-edge-governance-paths: git worktree required" >&2
  exit 1
fi

mapfile -t changed_files < <(git diff --name-only "origin/${base_ref}"...HEAD 2>/dev/null || git diff --name-only "${base_ref}"...HEAD)
(( ${#changed_files[@]} > 0 )) || changed_files=()

python3 - "$scope" "${changed_files[@]}" <<'PY'
import fnmatch
import pathlib
import re
import sys

scope = sys.argv[1]
changed = sys.argv[2:]

static_patterns = [
    "supabase/config.toml",
    "supabase/functions/**",
    "scripts/check-edge-function-governance.sh",
    ".github/workflows/submit-central-scan-production-release.yml",
    ".github/workflows/whatsapp-content-interpret-production-release.yml",
    "scripts/check-indusfood-edge-production-release.rb",
    "scripts/check-indusfood-phase-a-recovery.rb",
    ".github/workflows/wa-postcutover-db-certification.yml",
    "scripts/check-wa-postcutover-db-certificate.sh",
    "scripts/wa-postcutover-db-evidence.py",
    "scripts/tests/test-wa-postcutover-db-evidence.py",
    "scripts/lib/whatsapp-packet-ai-worker-v31-rollback-completion.json",
    "scripts/lib/whatsapp-content-interpret-v29-rollback-completion.json",
    "scripts/lib/whatsapp-content-interpret-v37-rollback-completion.json",
    "scripts/lib/whatsapp-packet-ai-worker-v39-rollback-completion.json",
    "scripts/lib/whatsapp-packet-ai-worker-v43-rollback-completion.json",
    "scripts/lib/whatsapp-packet-ai-worker-v51-rollback-completion.json",
    "scripts/check-edge-function-auth-registry.sh",
    "scripts/check-edge-function-source-reconciliation.sh",
    "scripts/check-whatsapp-webhook-recertification.sh",
    "scripts/check-whatsapp-webhook-production-release.sh",
    "scripts/tests/verify-check-whatsapp-webhook-production-release.sh",
    ".github/workflows/whatsapp-packet-ai-worker-production-release.yml",
    "scripts/tests/test-worker-deployment-attestation-workflow.py",
    "scripts/check-whatsapp-packet-ai-worker-production-release.sh",
    "scripts/tests/verify-check-whatsapp-packet-ai-worker-production-release.sh",
    "scripts/sql/verify-whatsapp-packet-ai-worker-production-runtime.sql",
    ".github/workflows/whatsapp-packet-ai-consumer-production-release.yml",
    "scripts/check-whatsapp-packet-ai-consumer-production-release.sh",
    "scripts/tests/verify-check-whatsapp-packet-ai-consumer-production-release.sh",
    "scripts/tests/test-whatsapp-packet-ai-consumer-release-evidence.py",
    "scripts/whatsapp-packet-ai-consumer-release-evidence.py",
    "scripts/observe-whatsapp-packet-ai-consumer-ticks.sh",
    "scripts/sql/verify-whatsapp-packet-ai-consumer-production-runtime.sql",
    "scripts/sql/snapshot-whatsapp-packet-ai-consumer-production-state.sql",
    "scripts/sql/observe-whatsapp-packet-ai-consumer-production-ticks.sql",
    "scripts/lib/whatsapp-packet-ai-consumer-v5-rollback-completion.json",
    "scripts/lib/whatsapp-packet-ai-consumer-v24-rollback-completion.json",
    "scripts/lib/whatsapp-packet-ai-consumer-v32-rollback-completion.json",
    "scripts/lib/whatsapp-packet-ai-consumer-v35-rollback-completion.json",
    "scripts/check-admin-provision-user-production-first-deploy.sh",
    "scripts/tests/verify-check-admin-provision-user-production-first-deploy.sh",
    "scripts/sql/verify-admin-provision-user-production-db-prerequisites.sql",
    "scripts/edge-function-source-manifest.py",
    "scripts/edge-function-rollback-completion.py",
    "scripts/capture-live-edge-function-rollback-artifacts.sh",
    "scripts/tests/verify-capture-live-edge-function-rollback-artifacts.sh",
    "scripts/lib/whatsapp-packet-ai-worker-v20-rollback-completion.json",
    "scripts/lib/whatsapp-packet-ai-worker-v21-rollback-completion.json",
    "scripts/tests/verify-edge-function-source-manifest.sh",
    "scripts/check-studio-inbox-bridge-certification.sh",
    "scripts/check-integration-health-verification.sh",
    "scripts/check-edge-registry-config-reconciliation.sh",
    "scripts/check-whatsapp-gemini-retry-contract.sh",
    "scripts/check-integration-retry-contract.sh",
    "scripts/check-edge-runtime-certification.sh",
    "scripts/detect-pr-edge-governance-paths.sh",
    "scripts/check-preview-edge-runtime-secrets-config.sh",
    "scripts/check-preview-edge-runtime-secrets-readiness.sh",
    "scripts/resolve-current-pr-preview-ref.sh",
    "scripts/resolve-current-pr-preview-ref-from-branches.py",
    "scripts/ensure-supabase-preview-branch.sh",
    "scripts/ensure-supabase-preview-branch.py",
    "scripts/supabase_preview_branch_lib.py",
    "scripts/classify-supabase-preview-check.py",
    "scripts/wait-for-current-pr-preview-ref.sh",
    "scripts/wait-for-supabase-preview-check.sh",
    "scripts/materialize-supabase-env-preview.sh",
    "scripts/upload-preview-dotenvx-keys.sh",
    "scripts/verify-preview-env-decryptable.sh",
    "scripts/upload-production-dotenvx-key.py",
    "scripts/tests/verify-preview-edge-runtime-secrets-targeting.sh",
    "scripts/tests/verify-preview-dotenv-authority-hardening.sh",
    "scripts/verify-preview-dotenv-crypto-authority.sh",
    "scripts/check-preview-hosted-proof-preconditions.sh",
    "scripts/load-preview-dotenvx-keys.sh",
    "scripts/verify-production-dotenvx-authority.sh",
    "scripts/list-production-secret-names.py",
    "supabase/.env.preview",
    "supabase/PREVIEW_EDGE_SECRETS.md",
    ".github/workflows/sync-preview-cert-edge-secrets.yml",
    "docs/security/EDGE_FUNCTION_*.md",
    "docs/security/WHATSAPP_WEBHOOK_*.md",
    "docs/security/WHATSAPP_CLICK2API_*.md",
    "docs/security/WHATSAPP_STUDIO_INBOX_BRIDGE_*.md",
    "docs/security/INTEGRATION_HEALTH_*.md",
    "docs/security/edge-function-auth-registry-*.csv",
    "docs/security/edge-function-source-reconciliation-*.csv",
    ".github/workflows/edge-function-governance.yml",
    ".github/workflows/whatsapp-webhook-production-release.yml",
    ".github/workflows/catalogue-media-promote-production-release.yml",
    "scripts/check-catalogue-media-promote-production-release.sh",
    "scripts/tests/verify-check-catalogue-media-promote-production-release.sh",
    ".github/workflows/whatsapp-webhook-production-rollback.yml",
    ".github/workflows/whatsapp-webhook-production-rollback-v168.yml",
    ".github/workflows/whatsapp-webhook-production-rollback-v179.yml",
    ".github/workflows/whatsapp-webhook-production-rollback-v196.yml",
    ".github/workflows/whatsapp-webhook-production-rollback-v198.yml",
    ".github/workflows/whatsapp-webhook-production-rollback-v199.yml",
    ".github/workflows/admin-provision-user-production-first-deploy.yml",
    ".github/workflows/admin-provision-user-production-remove.yml",
    ".github/workflows/studio-ai-copy-qa-preflight.yml",
    ".github/workflows/studio-ai-copy-qa-commission.yml",
    ".github/workflows/studio-ai-copy-qa-release.yml",
    ".github/workflows/genie-qa-gate4-edge-release.yml",
    ".github/workflows/genie-qa-wa18-held-edge-release.yml",
    "scripts/genie-qa/stage_wa18_held.py",
    "scripts/genie-qa/wa18_held_release.sh",
    "scripts/genie-qa/wa18_held_db_guard.sql",
    "scripts/tests/test_wa18_held_release.py",
    "scripts/tests/test_genie_qa_gate4_edge_release.py",
    "scripts/tests/test_studio_qa_release_hold.rb",
    "scripts/tests/test_studio_qa_commission.rb",
    "scripts/tests/test_studio_qa_bundle.py",
    "scripts/studio-qa/**",
    "scripts/tests/test_studio_qa_ai_copy.py",
    "FUNCTION_OWNERSHIP.md",
]

runtime_patterns = [
    "supabase/config.toml",
    "supabase/functions/_shared/**",
    "supabase/.env.preview",
    "scripts/materialize-supabase-env-preview.sh",
    "scripts/upload-preview-dotenvx-keys.sh",
    "scripts/verify-preview-env-decryptable.sh",
    "scripts/ensure-supabase-preview-branch.sh",
    "scripts/ensure-supabase-preview-branch.py",
    "scripts/supabase_preview_branch_lib.py",
    "scripts/classify-supabase-preview-check.py",
    "scripts/wait-for-current-pr-preview-ref.sh",
    "scripts/wait-for-supabase-preview-check.sh",
    "scripts/resolve-current-pr-preview-ref.sh",
    "scripts/resolve-current-pr-preview-ref-from-branches.py",
    "scripts/check-preview-edge-runtime-secrets-readiness.sh",
]


def matches(path: str, patterns: list[str]) -> bool:
    return any(fnmatch.fnmatch(path, pattern) for pattern in patterns)


def preview_configured_function_source(path: str) -> bool:
    prefix = "supabase/functions/"
    if not path.startswith(prefix):
        return False

    relative = path[len(prefix):]
    if "/" not in relative:
        return False

    function_name = relative.split("/", 1)[0]
    if not function_name or function_name == "_shared":
        return False

    try:
        config = pathlib.Path("supabase/config.toml").read_text(encoding="utf-8")
    except OSError:
        # Fail conservatively: if preview configuration cannot be read, require
        # runtime governance rather than silently skipping it.
        return True

    section = re.compile(rf"(?m)^\[functions\.{re.escape(function_name)}\]\s*$")
    return section.search(config) is not None


static = any(matches(path, static_patterns) for path in changed)
runtime = any(
    matches(path, runtime_patterns) or preview_configured_function_source(path)
    for path in changed
)

if scope == "static":
    print("true" if static else "false")
elif scope == "runtime":
    print("true" if runtime else "false")
else:
    print("true" if (static or runtime) else "false")
PY
