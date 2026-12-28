#!/usr/bin/env bash
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

release=".github/workflows/whatsapp-webhook-production-release.yml"
rollback=".github/workflows/whatsapp-webhook-production-rollback.yml"
rollback_v168=".github/workflows/whatsapp-webhook-production-rollback-v168.yml"
rollback_v173=".github/workflows/whatsapp-webhook-production-rollback-v173.yml"
rollback_v174=".github/workflows/whatsapp-webhook-production-rollback-v174.yml"
rollback_v175=".github/workflows/whatsapp-webhook-production-rollback-v175.yml"
rollback_v179=".github/workflows/whatsapp-webhook-production-rollback-v179.yml"
rollback_v196=".github/workflows/whatsapp-webhook-production-rollback-v196.yml"
rollback_v198=".github/workflows/whatsapp-webhook-production-rollback-v198.yml"
rollback_v199=".github/workflows/whatsapp-webhook-production-rollback-v199.yml"
plan="docs/security/WHATSAPP_WEBHOOK_PRODUCTION_MIGRATION_PLAN_2026-09-27.md"
ownership="FUNCTION_OWNERSHIP.md"
manifest="scripts/edge-function-source-manifest.py"
manifest_test="scripts/tests/verify-edge-function-source-manifest.sh"
governance_regression_test="scripts/tests/verify-check-whatsapp-webhook-production-release.sh"

fail() {
  echo "WHATSAPP WEBHOOK RELEASE GOVERNANCE VIOLATION: $*" >&2
  exit 1
}

require_file() {
  local path="$1"
  [[ -s "$path" ]] || fail "missing required file: $path"
}

require_contains() {
  local file="$1"
  local needle="$2"
  local label="$3"
  grep -Fq -- "$needle" "$file" || fail "$label missing from $file"
}

require_regex() {
  local file="$1"
  local regex="$2"
  local label="$3"
  grep -Eq -- "$regex" "$file" || fail "$label missing from $file"
}

require_job_regex() {
  local file="$1"
  local job="$2"
  local regex="$3"
  local label="$4"
  awk -v job="$job" -v regex="$regex" '
    $0 == "  " job ":" { in_job=1; next }
    in_job && $0 ~ /^  [A-Za-z0-9_-]+:$/ { exit }
    in_job && $0 ~ regex { found=1 }
    END { exit(found ? 0 : 1) }
  ' "$file" || fail "$label missing from $file job $job"
}

require_job_order() {
  local file="$1"
  local job="$2"
  local first="$3"
  local second="$4"
  local label="$5"
  awk -v job="$job" -v first="$first" -v second="$second" '
    $0 == "  " job ":" { in_job=1; next }
    in_job && $0 ~ /^  [A-Za-z0-9_-]+:$/ { exit }
    in_job && index($0, first) {
      if (first_line) duplicate=1
      first_line=NR
    }
    in_job && index($0, second) {
      if (second_line) duplicate=1
      second_line=NR
    }
    END {
      exit(first_line && second_line && first_line < second_line && !duplicate ? 0 : 1)
    }
  ' "$file" || fail "$label missing, duplicated, or out of order in $file job $job"
}

reject_regex() {
  local file="$1"
  local regex="$2"
  local label="$3"
  if grep -Eq -- "$regex" "$file"; then
    fail "$label detected in $file"
  fi
}

# Parse real YAML steps rather than matching unrelated lines across the workflow.
validate_rollback_run_guards() {
  local file="$1"
  ruby -ryaml -rshellwords - "$file" <<'RUBY' || fail "invalid rollback fetch or diagnostics guard in $file"
workflow = YAML.safe_load(File.read(ARGV.fetch(0)), aliases: false)
jobs = workflow.fetch("jobs")
rollback_steps = jobs.fetch("rollback").fetch("steps")
all_steps = jobs.values.flat_map { |job| job.fetch("steps", []) }
uploads = rollback_steps.select { |step| step.fetch("uses", "").start_with?("actions/upload-artifact@") }
verified = uploads.select { |step| step.fetch("with").fetch("name").start_with?("whatsapp-webhook-production-rollback-result-") }
diagnostics = uploads.select { |step| step.fetch("with").fetch("name").start_with?("whatsapp-webhook-production-rollback-failure-") }
abort "unexpected rollback artifact upload" unless uploads.length == 2 && verified.length == 1 && diagnostics.length == 1
abort "verified upload must remain success-only" if verified.first.key?("if")
scan_steps = rollback_steps.select { |step| step["id"] == "failure_scan" }
abort "missing or duplicate failure scan" unless scan_steps.length == 1 && scan_steps.first["if"] == "failure()"
scan = scan_steps.first
diagnostics.each do |step|
  abort "diagnostics upload must depend on its preceding scan" unless step["if"] == "failure() && steps.failure_scan.outcome == 'success'" &&
    rollback_steps.index(scan) < rollback_steps.index(step)
end
all_steps.each do |step|
  next unless step.fetch("uses", "").start_with?("actions/upload-artifact@")
  artifact = step.fetch("with").fetch("name")
  if artifact.start_with?("whatsapp-webhook-production-rollback-failure-") || step.fetch("name", "").include?("Upload rollback failure diagnostics")
    abort "unexpected diagnostics upload outside approved step" unless diagnostics.any? { |approved| approved.equal?(step) }
  end
end

source_steps = jobs.fetch("preflight").fetch("steps").select { |step| step["id"] == "artifact" }
abort "missing or duplicate source verification step" unless source_steps.length == 1
source_step = source_steps.first
source_fetches = all_steps.flat_map do |step|
  step.fetch("run", "").gsub(/\\\r?\n/, " ").lines.filter_map do |line|
    next if line.lstrip.start_with?("#")
    next unless line.match?(/\bcurl\b/) && line.include?("source-release-run.json")
    [step, Shellwords.split(line)]
  end
end
expected = ["curl", "-fsS", "-H", "Authorization: Bearer $GH_TOKEN", "-H",
            "Accept: application/vnd.github+json", "$api/attempts/$SOURCE_RUN_ATTEMPT",
            "-o", "source-release-run.json"]
abort "source run must be fetched exactly once for requested attempt" unless source_fetches.length == 1 &&
  source_fetches.first.first.equal?(source_step) && source_fetches.first.last == expected
# Compare the active, ordered verification block, not tokens in comments.
# The exact jq predicate is intentionally pinned with the attempt-specific fetch.
active = source_step.fetch("run").gsub(/\\\r?\n/, " ").lines.reject { |line| line.strip.empty? || line.lstrip.start_with?("#") }
expected_block = <<~'SHELL'
  set -euo pipefail
  api="https://api.github.com/repos/$GITHUB_REPOSITORY/actions/runs/$SOURCE_RUN_ID"
  curl -fsS -H "Authorization: Bearer $GH_TOKEN" -H "Accept: application/vnd.github+json" "$api/attempts/$SOURCE_RUN_ATTEMPT" -o source-release-run.json
  jq -e --arg expected_sha "$SOURCE_RELEASE_SHA" --argjson expected_attempt "$SOURCE_RUN_ATTEMPT" '.event == "workflow_dispatch"
    and .name == "WhatsApp Webhook Production Release"
    and .path == ".github/workflows/whatsapp-webhook-production-release.yml"
    and .status == "completed"
    and (.conclusion == "success" or .conclusion == "failure" or .conclusion == "cancelled")
    and .head_sha == $expected_sha
    and .run_attempt == $expected_attempt' source-release-run.json >/dev/null
SHELL
# Only normalize shell/jq formatting outside quoted literals.
normalize = lambda do |lines|
  lines.map do |line|
    line.strip.gsub(/"[^"]*"|'[^']*'|[ \t]+/) do |part|
      part.start_with?('"', "'") ? part : " "
    end
  end
end
expected_lines = normalize.call(expected_block.lines)
abort "source attempt validation must execute immediately after the pinned fetch" unless
  normalize.call(active.take(expected_lines.length)) == expected_lines
RUBY
}

validate_shared_release_concurrency() {
  local file="$1"
  ruby -ryaml - "$file" <<'RUBY' || fail "invalid shared release/rollback concurrency lock in $file"
workflow = YAML.safe_load(File.read(ARGV.fetch(0)), aliases: false)
abort "exact top-level concurrency lock required" unless workflow.fetch("concurrency") ==
  { "group" => "whatsapp-webhook-production-release", "cancel-in-progress" => false }
RUBY
}

validate_release_prerequisite_artifact() {
  local file="$1"
  ruby -ryaml - "$file" <<'RUBY' || fail "invalid database prerequisite artifact binding in $file"
workflow = YAML.safe_load(File.read(ARGV.fetch(0)), aliases: false)
abort "exact top-level database prerequisite artifact required" unless
  workflow.fetch("env").fetch("DB_PREREQ_ARTIFACT") ==
  "production-migration-deployment-ec80358934c8be41c7e9843adafbf3afe1389f48"
RUBY
}

validate_workflow_on_triggers() {
  local file="$1"
  awk '
    BEGIN {
      key_count = 0
    }
    /^on:[[:space:]]*$/ || /^on:[[:space:]]+/ {
      saw_on = 1
      in_on = 1
      next
    }
    in_on && /^[^[:space:]#]/ {
      in_on = 0
    }
    in_on {
      if ($0 ~ /^[[:space:]]*(#|$)/) {
        next
      }
      if (match($0, /^[[:space:]]+/)) {
        indent = RLENGTH
        rest = substr($0, RLENGTH + 1)
        if (match(rest, /^[A-Za-z0-9_-]+:/)) {
          key = substr(rest, 1, RLENGTH - 1)
          key_count++
          indents[key_count] = indent
          keys[key_count] = key
        }
      }
    }
    END {
      if (!saw_on) {
        print "missing top-level on mapping"
        exit 1
      }
      if (key_count == 0) {
        print "empty workflow on mapping"
        exit 1
      }
      min_indent = indents[1]
      for (i = 2; i <= key_count; i++) {
        if (indents[i] < min_indent) {
          min_indent = indents[i]
        }
      }
      has_dispatch = 0
      direct_trigger_count = 0
      for (i = 1; i <= key_count; i++) {
        if (indents[i] != min_indent) {
          continue
        }
        direct_trigger_count++
        if (keys[i] == "workflow_dispatch") {
          has_dispatch = 1
          continue
        }
        printf "disallowed production trigger %s under on mapping; manual workflow_dispatch only\n", keys[i]
        exit 1
      }
      if (!has_dispatch) {
        print "workflow_dispatch missing from on mapping"
        exit 1
      }
      if (direct_trigger_count < 1) {
        print "empty workflow on mapping"
        exit 1
      }
    }
  ' "$file" || fail "invalid workflow trigger structure in $file"
}

validate_authoritative_workflow_permissions_block() {
  local block="$1"
  local label="$2"
  local line scope level
  local seen_contents=0
  local seen_actions=0

  if grep -Eq 'write-all|read-all|:[[:space:]]*write([[:space:]]|$)' <<<"$block"; then
    fail "elevated GitHub token permission in $label"
  fi
  if grep -Eq '^permissions:[[:space:]]+(read-all|write-all|none)' <<<"$block"; then
    fail "inline elevated GitHub token permission in $label"
  fi

  while IFS= read -r line; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ "$line" =~ ^[[:space:]]*$ ]] && continue
    [[ "$line" =~ ^permissions:[[:space:]]*$ ]] && continue
    if [[ "$line" =~ ^[[:space:]]*([A-Za-z0-9_-]+):[[:space:]]*(read|write|none)[[:space:]]*$ ]]; then
      scope="${BASH_REMATCH[1]}"
      level="${BASH_REMATCH[2]}"
      case "${scope}:${level}" in
        contents:read)
          seen_contents=1
          ;;
        actions:read)
          seen_actions=1
          ;;
        attestations:read)
          [[ "$label" == "workflow permissions in .github/workflows/whatsapp-packet-ai-worker-production-release.yml" || "$label" == "workflow permissions in .github/workflows/whatsapp-packet-ai-consumer-production-release.yml" ]] || fail "disallowed permission scope ${scope}:${level} in $label"
          ;;
        *)
          fail "disallowed permission scope ${scope}:${level} in $label"
          ;;
      esac
      continue
    fi
    fail "unrecognized permissions syntax in $label: $line"
  done <<<"$block"

  [[ "$seen_contents" -eq 1 ]] || fail "read-only contents permission missing from $label"
  [[ "$seen_actions" -eq 1 ]] || fail "read-only Actions permission missing from $label"
}

reject_job_permissions_overrides() {
  local file="$1"
  if awk '
    BEGIN {
      in_jobs = 0
      found = 0
      key_count = 0
      perm_count = 0
    }
    /^jobs:[[:space:]]*$/ { in_jobs = 1; next }
    in_jobs && /^[^[:space:]#]/ { in_jobs = 0 }
    in_jobs {
      if ($0 ~ /^[[:space:]]*(#|$)/) {
        next
      }
      if (match($0, /^[[:space:]]+/)) {
        indent = RLENGTH
        rest = substr($0, RLENGTH + 1)
        if (rest ~ /^permissions:/) {
          perm_count++
          permissions_indents[perm_count] = indent
        }
        if (match(rest, /^[A-Za-z0-9_-]+:/)) {
          key_count++
          indents[key_count] = indent
        }
      }
    }
    END {
      if (key_count == 0) {
        exit 1
      }
      min_indent = indents[1]
      for (i = 2; i <= key_count; i++) {
        if (indents[i] < min_indent) {
          min_indent = indents[i]
        }
      }
      for (i = 1; i <= perm_count; i++) {
        if (permissions_indents[i] > min_indent) {
          found = 1
          break
        }
      }
      exit(found ? 0 : 1)
    }
  ' "$file" >/dev/null 2>&1; then
    fail "job-level permissions override detected in $file; workflow permissions are authoritative"
  fi
}

validate_workflow_permissions() {
  local file="$1"
  local workflow_block

  workflow_block="$(
    awk '
      /^permissions:/ {
        print $0
        if ($0 ~ /^permissions:[[:space:]]*$/) {
          in_block = 1
        }
        next
      }
      in_block && /^[^[:space:]#]/ { exit }
      in_block { print; next }
    ' "$file"
  )"
  [[ -n "$workflow_block" ]] || fail "workflow-level permissions block missing from $file"
  validate_authoritative_workflow_permissions_block "$workflow_block" "workflow permissions in $file"
  if [[ "$file" == ".github/workflows/whatsapp-packet-ai-worker-production-release.yml" || "$file" == ".github/workflows/whatsapp-packet-ai-consumer-production-release.yml" ]]; then
    # Parse the worker/consumer job map rather than searching permissions globally.
    # Only jobs.deploy may override permissions, and its scopes must match exactly.
    local permission_lines
    permission_lines="$(awk '
      /^jobs:[[:space:]]*$/ { in_jobs=1; next }
      in_jobs && /^[^[:space:]#]/ { in_jobs=0 }
      in_jobs && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ {
        job=$1; sub(/:$/, "", job); in_permissions=0; next
      }
      in_jobs && /^    permissions:/ {
        if (job != "deploy") { print "UNAUTHORIZED_JOB:" job; next }
        if ($0 !~ /^    permissions:[[:space:]]*$/) { print "DEPLOY_INLINE_PERMISSIONS"; next }
        print "DEPLOY_PERMISSION_BLOCK"; in_permissions=1; next
      }
      in_permissions && /^    [A-Za-z0-9_-]+:/ { in_permissions=0 }
      in_permissions && /^      [A-Za-z0-9_-]+:[[:space:]]*/ {
        line=$0; sub(/^[[:space:]]*/, "", line); print line
      }
    ' "$file")"
    local expected_permissions
    expected_permissions="$(printf '%s\n' 'DEPLOY_PERMISSION_BLOCK' 'contents: read' 'actions: read' 'id-token: write' 'attestations: write')"
    [[ "$permission_lines" == "$expected_permissions" ]] || fail "worker deploy permissions must match exact protected signing allowlist"
    require_job_regex "$file" "deploy" '^    environment: supabase-production$' "protected worker deploy job"
  else
    reject_job_permissions_overrides "$file"
  fi
}

require_exact_count() {
  local file="$1"
  local regex="$2"
  local expected="$3"
  local label="$4"
  local actual
  actual="$(grep -Ec -- "$regex" "$file" || true)"
  [[ "$actual" -eq "$expected" ]] || fail "$label count is $actual in $file; expected $expected"
}

line_of() {
  local file="$1"
  local needle="$2"
  local label="$3"
  local lines
  lines="$(grep -nF -- "$needle" "$file" | cut -d: -f1 || true)"
  [[ -n "$lines" ]] || fail "$label missing from $file"
  [[ "$(printf '%s\n' "$lines" | wc -l | tr -d ' ')" -eq 1 ]] || fail "$label must occur exactly once in $file"
  printf '%s' "$lines"
}

require_order() {
  local file="$1"
  shift
  local previous=0
  local label needle current
  while [[ "$#" -gt 0 ]]; do
    label="$1"
    needle="$2"
    shift 2
    current="$(line_of "$file" "$needle" "$label")"
    [[ "$current" -gt "$previous" ]] || fail "$label is out of order in $file"
    previous="$current"
  done
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
for required in "$release" "$rollback" "$rollback_v168" "$rollback_v173" "$rollback_v174" "$rollback_v175" "$rollback_v179" "$rollback_v196" "$rollback_v198" "$rollback_v199" "$plan" "$ownership" "$manifest" "$manifest_test" "$governance_regression_test"; do
  require_file "$required"
done

# Structural uniqueness: iterative edits must never leave duplicate production jobs.
require_exact_count "$release" '^  preflight:$' 1 "release preflight job"
require_exact_count "$release" '^  deploy:$' 1 "release deploy job"
require_exact_count "$release" '^  certify-existing:$' 1 "release recovery certification job"
require_exact_count "$rollback" '^  preflight:$' 1 "rollback preflight job"
require_exact_count "$rollback" '^  rollback:$' 1 "rollback mutation job"
require_exact_count "$rollback_v168" '^  preflight:$' 1 "v168 rollback preflight job"
require_exact_count "$rollback_v168" '^  rollback:$' 1 "v168 rollback mutation job"
require_exact_count "$rollback_v173" '^  preflight:$' 1 "v173 rollback preflight job"
require_exact_count "$rollback_v173" '^  rollback:$' 1 "v173 rollback mutation job"
require_exact_count "$rollback_v174" '^  preflight:$' 1 "v174 rollback preflight job"
require_exact_count "$rollback_v174" '^  rollback:$' 1 "v174 rollback mutation job"
require_exact_count "$rollback_v175" '^  preflight:$' 1 "v175 rollback preflight job"
require_exact_count "$rollback_v175" '^  rollback:$' 1 "v175 rollback mutation job"
require_exact_count "$rollback_v179" '^  preflight:$' 1 "v179 rollback preflight job"
require_exact_count "$rollback_v179" '^  rollback:$' 1 "v179 rollback mutation job"
require_exact_count "$rollback_v196" '^  preflight:$' 1 "v196 rollback preflight job"
require_exact_count "$rollback_v196" '^  rollback:$' 1 "v196 rollback mutation job"
require_exact_count "$rollback_v198" '^  preflight:$' 1 "v198 rollback preflight job"
require_exact_count "$rollback_v198" '^  rollback:$' 1 "v198 rollback mutation job"
require_exact_count "$rollback_v199" '^  preflight:$' 1 "v199 rollback preflight job"
require_exact_count "$rollback_v199" '^  rollback:$' 1 "v199 rollback mutation job"

for workflow in "$release" "$rollback" "$rollback_v168" "$rollback_v173" "$rollback_v174" "$rollback_v175" "$rollback_v179" "$rollback_v196" "$rollback_v198" "$rollback_v199"; do
  validate_workflow_on_triggers "$workflow"
  validate_workflow_permissions "$workflow"

  validate_shared_release_concurrency "$workflow"
  require_contains "$workflow" "environment: supabase-production-readonly" "read-only production environment gate"
  if [[ "$workflow" == "$release" ]]; then
    require_job_regex "$workflow" "deploy" '^    environment: supabase-production$' "production mutation environment gate"
  else
    require_job_regex "$workflow" "rollback" '^    environment: supabase-production$' "production mutation environment gate"
  fi
  require_contains "$workflow" "persist-credentials: false" "checkout credential hardening"
  require_contains "$workflow" "SUPABASE_PROJECT_REF: tcxvcatsqqertcnycuop" "canonical production project binding"
  require_contains "$workflow" "FUNCTION_NAME: whatsapp-webhook" "named function binding"
  require_contains "$workflow" "SUPABASE_CLI_VERSION: 2.117.0" "pinned Supabase CLI"

  reject_regex "$workflow" 'SUPABASE_DB_URL|supabase[[:space:]]+db[[:space:]]+(push|reset|query)|supabase[[:space:]]+migration[[:space:]]+(up|repair)|supabase[[:space:]]+secrets[[:space:]]+(set|unset)' "database or secret mutation authority"
  reject_regex "$workflow" 'supabase[[:space:]]+functions[[:space:]]+deploy[[:space:]]+[$"{]' "variable Edge deploy target"
  reject_regex "$workflow" 'uses:[[:space:]]+actions/(checkout|upload-artifact|download-artifact)@v[0-9]+' "unpinned first-party action"

  broad_count="$(grep -Ec 'supabase[[:space:]]+functions[[:space:]]+deploy([[:space:]]|$)' "$workflow" || true)"
  named_count="$(grep -Ec 'supabase[[:space:]]+functions[[:space:]]+deploy[[:space:]]+whatsapp-webhook([[:space:]]|$)' "$workflow" || true)"
  [[ "$broad_count" -eq 1 && "$named_count" -eq 1 ]] || fail "every deploy in $workflow must be exactly one literal whatsapp-webhook deploy"

  require_contains "$workflow" 'test "${GITHUB_REF}" = "refs/heads/main"' "protected branch check"
  require_contains "$workflow" 'git fetch --quiet origin refs/heads/main:refs/remotes/origin/main' "current-main fetch"
  require_contains "$workflow" 'test "$(git rev-parse refs/remotes/origin/main)" = "$GITHUB_SHA"' "current-main equality check"
  require_contains "$workflow" 'WHATSAPP_WEBHOOK_VERIFY_TOKEN' "verify-token secret-name readiness"
  require_contains "$workflow" 'CLICK2API_API_KEY' "Click2API secret-name readiness"
  require_contains "$workflow" 'Direct Meta callback remains fail-closed without an app secret; Click2API-primary production ingress remains eligible.' "Click2API-primary direct-Meta fail-closed readiness"
  reject_regex "$workflow" 'WhatsApp provider app-secret name is not configured in production' "obsolete mandatory direct-Meta app-secret gate"
  require_contains "$workflow" '${{ github.run_attempt }}' "retry-safe evidence naming"
  require_contains "$workflow" 'if-no-files-found: error' "required artifact failure policy"
done

# Forward release baseline, provenance, source attestation, rollback capture and final evidence.
require_contains "$release" 'certify_existing:' "read-only recovery certification input"
require_job_regex "$release" "certify-existing" '^    environment: supabase-production-readonly$' "read-only recovery certification environment"
require_job_regex "$release" "certify-existing" "inputs\.certify_existing == true && inputs\.deploy == false" "mutually exclusive recovery certification condition"
require_job_regex "$release" "certify-existing" 'SOURCE_DEPLOY_RUN_ID: "36360119159"' "source deployment run binding"
require_job_regex "$release" "certify-existing" 'productionMutationPerformed: false' "explicit no-mutation recovery attestation"
require_job_regex "$release" "certify-existing" 'RECOVERY_CERTIFIED' "recovery certification attestation"
require_job_regex "$release" "certify-existing" 'Run provider-aware non-customer authentication and header certification checks' "provider-aware recovery smoke step"
require_job_regex "$release" "certify-existing" '\?source=click2api&token=definitely-invalid' "Click2API invalid-token recovery probe"
require_job_regex "$release" "certify-existing" 'app_secret_not_configured' "direct-Meta no-secret fail-closed recovery assertion"
require_job_regex "$release" "certify-existing" 'click2apiInvalidToken: \{status: 403, error: "verify_token_invalid"\}' "Click2API recovery attestation semantics"
require_job_regex "$release" "certify-existing" 'directMetaWithoutSecret: \{status: 500, error: "app_secret_not_configured"\}' "direct-Meta recovery attestation semantics"
require_contains "$rollback_v168" 'ROLLBACK_TO_VERSION: "168"' "v168 rollback authority required before forward deployment"
require_job_regex "$release" "certify-existing" 'Recheck live v168 metadata immediately before recovery attestation' "final live metadata recheck"
require_job_regex "$release" "certify-existing" 'live-function-certification-final.json' "final live metadata evidence"
require_job_regex "$release" "certify-existing" 'finalLiveMetadataRechecked: true' "final live metadata attestation flag"
require_job_order "$release" "certify-existing" \
  'Run provider-aware non-customer authentication and header certification checks' \
  'Recheck live v168 metadata immediately before recovery attestation' \
  "recovery smoke before final live metadata recheck"
require_job_order "$release" "certify-existing" \
  'Recheck live v168 metadata immediately before recovery attestation' \
  'Build recovery certification attestation' \
  "final live metadata recheck before recovery attestation"
require_contains "$release" 'no-store[[:space:]]*$' "CRLF-safe cache-control smoke matcher"
require_contains "$release" 'nosniff[[:space:]]*$' "CRLF-safe nosniff smoke matcher"
reject_regex "$release" '\\r\?\$' "broken literal-r HTTP header matcher"
require_job_regex "$release" "preflight" '^      - name: Set up Deno for executable webhook recertification$' "named Deno recertification setup step"
require_job_regex "$release" "preflight" '^        uses: denoland/setup-deno@22d081ff2d3a40755e97629de92e3bcbfa7cf2ed$' "pinned Deno setup for executable webhook recertification"
require_job_regex "$release" "preflight" '^          deno-version: v2\.x$' "Deno v2.x recertification setup"
require_job_order "$release" "preflight" \
  'uses: denoland/setup-deno@22d081ff2d3a40755e97629de92e3bcbfa7cf2ed' \
  'bash scripts/check-whatsapp-webhook-recertification.sh' \
  "Deno setup before executable webhook recertification"
require_contains "$release" 'EXPECTED_LIVE_VERSION: "199"' "known live version baseline"
require_contains "$release" 'EXPECTED_LIVE_BUNDLE_SHA: d3b7f7e583548b49f58c21eb612937c3fad65abe42ebc03317fe25969f0f98bb' "known live bundle baseline"
require_contains "$release" 'DB_PREREQ_RUN_ID: "51333159868"' "database prerequisite run binding"
require_contains "$release" 'DB_PREREQ_SHA: ec80358934c8be41c7e9843adafbf3afe1389f48' "database prerequisite SHA binding"
validate_release_prerequisite_artifact "$release"
require_contains "$release" 'supabase functions download whatsapp-webhook' "live source download"
require_contains "$release" '--use-api' "API-based source unbundling"
require_contains "$release" 'target-source-manifest.json' "reviewed source manifest"
require_contains "$release" 'live-source-manifest.json' "deployed source manifest"
require_regex "$release" 'diff -u[[:space:]\\]*[[:space:]]*target-source-manifest.json[[:space:]\\]*[[:space:]]*live-source-manifest.json' "reviewed/live source equality"
require_contains "$release" 'whatsapp-webhook-predeploy-v199.tar.gz' "v199 rollback source archive"
require_contains "$release" 'whatsapp-webhook-predeploy-v199-source-manifest.json' "captured v199 rollback source manifest"
reject_regex "$release" 'predeploy-v173|predeploy-v174|predeploy-v175|predeploy-v179' "stale v173/v174/v175/v179 rollback capture names in the v199 forward release lane"
reject_regex "$release" 'EXPECTED_LIVE_VERSION: "173"|53ad71aa519a6a654bf88e8718b08f3a06039b71fa78d28481efd64e1342651c|40356978870' "stale v173 baseline or database prerequisite pin in the forward release lane"
require_exact_count "$release" '\.version >= \$expected_version' 7 "live version floor paired with the exact bundle hash"
reject_regex "$release" '\.version == \$expected_version' "exact live version equality, which breaks when Supabase raises versions without a deployment"
require_contains "$release" "old_version \"\$(jq -er '.version' live-function-final-before.json)\"" "deployed version compared with the version read immediately before deployment"
require_contains "$release" 'ROLLBACK_ARCHIVE_SHA256' "rollback archive integrity binding"
require_contains "$release" 'ROLLBACK_SOURCE_CLOSURE_SHA256' "rollback source closure integrity binding"
require_contains "$release" 'manifest_source_closure_sha' "captured source closure equality check"
reject_regex "$release" 'click2apiWebhookAuth\.ts' "legacy v168 rollback dependency filename assertion"
require_contains "$release" 'Build successful release attestation' "successful release attestation"
require_contains "$release" 'whatsapp-webhook-release-attestation.json' "release attestation artifact"
require_contains "$release" 'Fail if access credentials leaked into text evidence' "post-deploy credential evidence scan"
require_contains "$release" 'Upload required verified release evidence' "required verified release upload"
require_contains "$release" 'Unexpected browser CORS header' "hardened no-browser-CORS runtime probe"
require_contains "$release" '.error == "verify_token_invalid"' "hardened invalid challenge semantic assertion"
require_contains "$release" '.error == "signature_missing"' "hardened missing signature semantic assertion"
require_contains "$release" 'test "$challenge_code" = "403"' "hardened invalid challenge status"
require_contains "$release" 'test "$post_code" = "401"' "hardened unauthenticated POST status"
require_contains "$release" 'test "$options_code" = "204"' "hardened OPTIONS status"

require_order "$release" \
  "rollback capture" "Capture restorable live source with pinned Supabase CLI" \
  "post-capture live recheck" "Recheck live baseline after rollback capture" \
  "rollback evidence validation" "Require complete rollback evidence before deployment" \
  "rollback evidence upload" "Upload immutable rollback evidence before deployment" \
  "final current-main/live recheck" "Recheck unchanged current main and live baseline immediately before deployment" \
  "named production deploy" "Deploy exact named function only" \
  "deployed metadata verification" "Verify deployed function metadata" \
  "deployed source closure verification" "Verify deployed source closure matches reviewed source" \
  "runtime authentication probes" "Run non-customer authentication and header smoke checks" \
  "release attestation" "Build successful release attestation" \
  "credential evidence scan" "Fail if access credentials leaked into text evidence" \
  "verified evidence upload" "Upload required verified release evidence"

# Rollback must be bound to the originating release evidence and exact current live state.
require_contains "$rollback" 'ROLLBACK_TO_VERSION: "167"' "rollback target version"
require_contains "$rollback" 'ROLLBACK_TO_BUNDLE_SHA: 8ae1f251335fe0b9fac952ec3444e858a313f2fe6d34f64cb561ca55d93c3426' "rollback target bundle baseline"
require_contains "$rollback" 'source_run_id:' "source release run input"
require_contains "$rollback" 'source_run_attempt:' "source release attempt input"
require_contains "$rollback" 'source_release_sha:' "source release SHA input"
require_contains "$rollback" 'expected_current_version:' "current live version input"
require_contains "$rollback" 'expected_current_bundle_sha:' "current live bundle input"
require_contains "$rollback" '.path == ".github/workflows/whatsapp-webhook-production-release.yml"' "forward workflow identity binding"
require_contains "$rollback" '.status == "completed"' "completed forward-run requirement"
require_contains "$rollback" '.run_attempt == $expected_attempt' "forward run-attempt binding"
require_contains "$rollback" 'artifact_name_encoded="$(jq -rn --arg value "$artifact_name" '\''$value | @uri'\'')"' "URL-encoded rollback artifact name"
require_contains "$rollback" '$api/artifacts?name=$artifact_name_encoded&per_page=100' "server-side rollback artifact name filter"
require_contains "$rollback" 'expected-rollback-source-manifest.json' "expected rollback source manifest"
require_contains "$rollback" 'live-rollback-source-manifest.json' "live rollback source manifest"
require_regex "$rollback" 'diff -u[[:space:]\\]*[[:space:]]*rollback-evidence/expected-rollback-source-manifest.json[[:space:]\\]*[[:space:]]*live-rollback-source-manifest.json' "rollback/live source equality"
require_contains "$rollback" 'Confirm stable rollback bundle metadata' "stable rollback bundle metadata confirmation"
require_contains "$rollback" 'deployedRollbackBundleSha256' "deployed rollback bundle hash attestation"
require_contains "$rollback" 'confirmedRollbackBundleSha256' "confirmed rollback bundle hash attestation"
require_contains "$rollback" '.deployedRollbackBundleSha256 == .confirmedRollbackBundleSha256' "rollback bundle hash equality assertion"
require_contains "$rollback" 'Build rollback attestation' "rollback attestation"
require_contains "$rollback" 'whatsapp-webhook-rollback-attestation.json' "rollback attestation artifact"
require_contains "$rollback" 'Fail if access credential leaked into rollback evidence' "rollback credential evidence scan"
require_contains "$rollback" 'Upload verified rollback evidence' "required rollback evidence upload"
require_contains "$rollback" 'Run v167-compatible non-customer rollback smoke checks' "v167-compatible rollback smoke step"
require_contains "$rollback" 'test "$challenge_code" = "403"' "v167 rollback invalid challenge status"
require_contains "$rollback" 'test "$post_code" = "401"' "v167 rollback unauthenticated POST status"
require_contains "$rollback" 'test "$options_code" = "200"' "v167 rollback OPTIONS status"
reject_regex "$rollback" 'verify_token_invalid|signature_missing|Unexpected browser CORS header after webhook rollback' "forward-only hardened response semantics in v167 rollback smoke"

require_order "$rollback" \
  "rollback request identity" "Validate rollback request identity and current main" \
  "source release verification" "Verify source release run and resolve rollback artifact" \
  "immutable rollback package validation" "Download and validate immutable rollback package" \
  "expected rollback source manifest" "Build expected rollback source manifest" \
  "preflight live state validation" "Verify exact live state to be rolled back" \
  "rollback preflight attestation" "Build rollback preflight attestation" \
  "normalized rollback package upload" "Upload normalized rollback package" \
  "rollback package/live-state revalidation" "Revalidate rollback package and exact current live state" \
  "final rollback live-state recheck" "Recheck unchanged current main and live state immediately before rollback" \
  "named rollback deploy" "Execute named rollback only" \
  "rollback metadata verification" "Verify rollback deployment metadata" \
  "rollback bundle metadata confirmation" "Confirm stable rollback bundle metadata" \
  "restored source closure verification" "Verify restored source closure" \
  "rollback compatibility probes" "Run v167-compatible non-customer rollback smoke checks" \
  "rollback attestation" "Build rollback attestation" \
  "rollback credential evidence scan" "Fail if access credential leaked into rollback evidence" \
  "verified rollback evidence upload" "Upload verified rollback evidence"

# v168 rollback authority preserves the actual pre-v169 live state without altering the historical v167 lane.
require_contains "$rollback_v168" 'ROLLBACK_TO_VERSION: "168"' "v168 rollback target version"
require_contains "$rollback_v168" 'ROLLBACK_TO_BUNDLE_SHA: 12329a45a2d46e880764825e88ffe23d4029e7e48f24cac832401312f9a57219' "v168 rollback target bundle baseline"
require_contains "$rollback_v168" 'whatsapp-webhook-predeploy-v168.tar.gz' "v168 rollback source archive"
require_contains "$rollback_v168" 'whatsapp-webhook-predeploy-v168-source-manifest.json' "v168 captured source manifest"
require_contains "$rollback_v168" 'ROLLBACK_SOURCE_CLOSURE_SHA256' "v168 captured source closure binding"
require_contains "$rollback_v168" 'captured_source_closure_sha' "v168 captured source closure equality check"
require_regex "$rollback_v168" 'diff -u[[:space:]\\]*[[:space:]]*source-rollback-artifact/whatsapp-webhook-predeploy-v168-source-manifest.json[[:space:]\\]*[[:space:]]*expected-rollback-source-manifest.json' "captured/extracted v168 source equality"
reject_regex "$rollback_v168" 'click2apiWebhookAuth\.ts' "legacy v168 rollback dependency filename assertion"
require_contains "$rollback_v168" 'source_run_id:' "v168 source release run input"
require_contains "$rollback_v168" 'source_run_attempt:' "v168 source release attempt input"
require_contains "$rollback_v168" 'source_release_sha:' "v168 source release SHA input"
require_contains "$rollback_v168" '.path == ".github/workflows/whatsapp-webhook-production-release.yml"' "v168 forward workflow identity binding"
require_contains "$rollback_v168" 'Run v168-compatible non-customer rollback smoke checks' "v168-compatible rollback smoke step"
require_contains "$rollback_v168" 'test "$challenge_code" = "403"' "v168 rollback invalid challenge status"
require_contains "$rollback_v168" '500:app_secret_not_configured|401:signature_missing' "v168 rollback allowed unauthenticated POST profiles"
require_contains "$rollback_v168" 'rollback-unauthenticated-post-status.txt' "v168 rollback observed POST status evidence"
require_contains "$rollback_v168" 'unauthenticated_post_status' "v168 rollback observed POST status attestation"
require_contains "$rollback_v168" 'unauthenticated_post_error' "v168 rollback observed POST error attestation"
require_contains "$rollback_v168" 'test "$options_code" = "204"' "v168 rollback OPTIONS status"
require_contains "$rollback_v168" 'preservedV168BundleSha256' "v168 preserved bundle attestation"
require_contains "$rollback_v168" 'deployedRollbackBundleSha256' "v168 deployed rollback bundle attestation"
require_contains "$rollback_v168" '.deployedRollbackBundleSha256 == .confirmedRollbackBundleSha256' "v168 rollback stable bundle assertion"
require_regex "$rollback_v168" 'diff -u[[:space:]\\]*[[:space:]]*rollback-evidence/expected-rollback-source-manifest.json[[:space:]\\]*[[:space:]]*live-rollback-source-manifest.json' "v168 rollback/live source equality"
require_order "$rollback_v168" \
  "v168 rollback request identity" "Validate rollback request identity and current main" \
  "v168 source release verification" "Verify source release run and resolve rollback artifact" \
  "v168 immutable rollback package validation" "Download and validate immutable rollback package" \
  "v168 expected rollback source manifest" "Build expected rollback source manifest" \
  "v168 preflight live state validation" "Verify exact live state to be rolled back" \
  "v168 rollback preflight attestation" "Build rollback preflight attestation" \
  "v168 normalized rollback package upload" "Upload normalized rollback package" \
  "v168 rollback package/live-state revalidation" "Revalidate rollback package and exact current live state" \
  "v168 final rollback live-state recheck" "Recheck unchanged current main and live state immediately before rollback" \
  "v168 named rollback deploy" "Execute named rollback only" \
  "v168 rollback metadata verification" "Verify rollback deployment metadata" \
  "v168 rollback bundle metadata confirmation" "Confirm stable rollback bundle metadata" \
  "v168 restored source closure verification" "Verify restored source closure" \
  "v168 rollback compatibility probes" "Run v168-compatible non-customer rollback smoke checks" \
  "v168 rollback attestation" "Build rollback attestation" \
  "v168 rollback credential evidence scan" "Fail if access credential leaked into rollback evidence" \
  "v168 verified rollback evidence upload" "Upload verified rollback evidence"

# v173 rollback authority preserves the actual current pre-repair live state while leaving historical v167/v168 intact.
require_contains "$rollback_v173" 'ROLLBACK_TO_VERSION: "173"' "v173 rollback target version"
require_contains "$rollback_v173" 'ROLLBACK_TO_BUNDLE_SHA: 53ad71aa519a6a654bf88e8718b08f3a06039b71fa78d28481efd64e1342651c' "v173 rollback target bundle baseline"
require_contains "$rollback_v173" 'whatsapp-webhook-predeploy-v173.tar.gz' "v173 rollback source archive"
require_contains "$rollback_v173" 'whatsapp-webhook-predeploy-v173-source-manifest.json' "v173 captured source manifest"
require_contains "$rollback_v173" 'ROLLBACK_SOURCE_CLOSURE_SHA256' "v173 captured source closure binding"
require_contains "$rollback_v173" 'captured_source_closure_sha' "v173 captured source closure equality check"
require_regex "$rollback_v173" 'diff -u[[:space:]\\]*[[:space:]]*source-rollback-artifact/whatsapp-webhook-predeploy-v173-source-manifest.json[[:space:]\\]*[[:space:]]*expected-rollback-source-manifest.json' "captured/extracted v173 source equality"
reject_regex "$rollback_v173" 'click2apiWebhookAuth\.ts' "legacy v173 rollback dependency filename assertion"
require_contains "$rollback_v173" 'source_run_id:' "v173 source release run input"
require_contains "$rollback_v173" 'source_run_attempt:' "v173 source release attempt input"
require_contains "$rollback_v173" 'source_release_sha:' "v173 source release SHA input"
require_contains "$rollback_v173" '.path == ".github/workflows/whatsapp-webhook-production-release.yml"' "v173 forward workflow identity binding"
require_contains "$rollback_v173" 'Run v173-compatible non-customer rollback smoke checks' "v173-compatible rollback smoke step"
require_contains "$rollback_v173" 'test "$challenge_code" = "403"' "v173 rollback invalid challenge status"
require_contains "$rollback_v173" '500:app_secret_not_configured|401:signature_missing' "v173 rollback allowed unauthenticated POST profiles"
require_contains "$rollback_v173" 'rollback-unauthenticated-post-status.txt' "v173 rollback observed POST status evidence"
require_contains "$rollback_v173" 'unauthenticated_post_status' "v173 rollback observed POST status attestation"
require_contains "$rollback_v173" 'unauthenticated_post_error' "v173 rollback observed POST error attestation"
require_contains "$rollback_v173" 'test "$options_code" = "204"' "v173 rollback OPTIONS status"
require_contains "$rollback_v173" 'preservedV173BundleSha256' "v173 preserved bundle attestation"
require_contains "$rollback_v173" 'deployedRollbackBundleSha256' "v173 deployed rollback bundle attestation"
require_contains "$rollback_v173" '.deployedRollbackBundleSha256 == .confirmedRollbackBundleSha256' "v173 rollback stable bundle assertion"
require_regex "$rollback_v173" 'diff -u[[:space:]\\]*[[:space:]]*rollback-evidence/expected-rollback-source-manifest.json[[:space:]\\]*[[:space:]]*live-rollback-source-manifest.json' "v173 rollback/live source equality"
require_order "$rollback_v173" \
  "v173 rollback request identity" "Validate rollback request identity and current main" \
  "v173 source release verification" "Verify source release run and resolve rollback artifact" \
  "v173 immutable rollback package validation" "Download and validate immutable rollback package" \
  "v173 expected rollback source manifest" "Build expected rollback source manifest" \
  "v173 preflight live state validation" "Verify exact live state to be rolled back" \
  "v173 rollback preflight attestation" "Build rollback preflight attestation" \
  "v173 normalized rollback package upload" "Upload normalized rollback package" \
  "v173 rollback package/live-state revalidation" "Revalidate rollback package and exact current live state" \
  "v173 final rollback live-state recheck" "Recheck unchanged current main and live state immediately before rollback" \
  "v173 named rollback deploy" "Execute named rollback only" \
  "v173 rollback metadata verification" "Verify rollback deployment metadata" \
  "v173 rollback bundle metadata confirmation" "Confirm stable rollback bundle metadata" \
  "v173 restored source closure verification" "Verify restored source closure" \
  "v173 rollback compatibility probes" "Run v173-compatible non-customer rollback smoke checks" \
  "v173 rollback attestation" "Build rollback attestation" \
  "v173 rollback credential evidence scan" "Fail if access credential leaked into rollback evidence" \
  "v173 verified rollback evidence upload" "Upload verified rollback evidence"

# v174 rollback authority preserves the live state the v174-baseline forward release replaces, while leaving historical v167/v168/v173 intact.
require_contains "$rollback_v174" 'ROLLBACK_TO_VERSION: "174"' "v174 rollback target version"
require_contains "$rollback_v174" 'ROLLBACK_TO_BUNDLE_SHA: c3fea9d3f817bea59ba5e69b342c44a44d92f1323d3bad171002e06a8a6b8a9e' "v174 rollback target bundle baseline"
require_contains "$rollback_v174" 'whatsapp-webhook-predeploy-v174.tar.gz' "v174 rollback source archive"
require_contains "$rollback_v174" 'whatsapp-webhook-predeploy-v174-source-manifest.json' "v174 captured source manifest"
require_contains "$rollback_v174" 'ROLLBACK_SOURCE_CLOSURE_SHA256' "v174 captured source closure binding"
require_contains "$rollback_v174" 'captured_source_closure_sha' "v174 captured source closure equality check"
require_regex "$rollback_v174" 'diff -u[[:space:]\\]*[[:space:]]*source-rollback-artifact/whatsapp-webhook-predeploy-v174-source-manifest.json[[:space:]\\]*[[:space:]]*expected-rollback-source-manifest.json' "captured/extracted v174 source equality"
reject_regex "$rollback_v174" 'click2apiWebhookAuth\.ts' "legacy v174 rollback dependency filename assertion"
require_contains "$rollback_v174" 'source_run_id:' "v174 source release run input"
require_contains "$rollback_v174" 'source_run_attempt:' "v174 source release attempt input"
require_contains "$rollback_v174" 'source_release_sha:' "v174 source release SHA input"
require_contains "$rollback_v174" '.path == ".github/workflows/whatsapp-webhook-production-release.yml"' "v174 forward workflow identity binding"
require_contains "$rollback_v174" 'Run v174-compatible non-customer rollback smoke checks' "v174-compatible rollback smoke step"
require_contains "$rollback_v174" 'test "$challenge_code" = "403"' "v174 rollback invalid challenge status"
require_contains "$rollback_v174" '401:signature_missing) ;;' "v174 rollback sole unauthenticated POST profile"
reject_regex "$rollback_v174" 'app_secret_not_configured' "v173-only unauthenticated POST tolerance in the v174 rollback"
require_contains "$rollback_v174" 'production-v174-known-baseline' "v174 rollback smoke profile"
require_contains "$rollback_v174" 'rollback-unauthenticated-post-status.txt' "v174 rollback observed POST status evidence"
require_contains "$rollback_v174" 'unauthenticated_post_status' "v174 rollback observed POST status attestation"
require_contains "$rollback_v174" 'unauthenticated_post_error' "v174 rollback observed POST error attestation"
require_contains "$rollback_v174" 'test "$options_code" = "204"' "v174 rollback OPTIONS status"
require_contains "$rollback_v174" 'preservedV174BundleSha256' "v174 preserved bundle attestation"
require_contains "$rollback_v174" 'deployedRollbackBundleSha256' "v174 deployed rollback bundle attestation"
require_contains "$rollback_v174" '.deployedRollbackBundleSha256 == .confirmedRollbackBundleSha256' "v174 rollback stable bundle assertion"
require_regex "$rollback_v174" 'diff -u[[:space:]\\]*[[:space:]]*rollback-evidence/expected-rollback-source-manifest.json[[:space:]\\]*[[:space:]]*live-rollback-source-manifest.json' "v174 rollback/live source equality"
require_order "$rollback_v174" \
  "v174 rollback request identity" "Validate rollback request identity and current main" \
  "v174 source release verification" "Verify source release run and resolve rollback artifact" \
  "v174 immutable rollback package validation" "Download and validate immutable rollback package" \
  "v174 expected rollback source manifest" "Build expected rollback source manifest" \
  "v174 preflight live state validation" "Verify exact live state to be rolled back" \
  "v174 rollback preflight attestation" "Build rollback preflight attestation" \
  "v174 normalized rollback package upload" "Upload normalized rollback package" \
  "v174 rollback package/live-state revalidation" "Revalidate rollback package and exact current live state" \
  "v174 final rollback live-state recheck" "Recheck unchanged current main and live state immediately before rollback" \
  "v174 named rollback deploy" "Execute named rollback only" \
  "v174 rollback metadata verification" "Verify rollback deployment metadata" \
  "v174 rollback bundle metadata confirmation" "Confirm stable rollback bundle metadata" \
  "v174 restored source closure verification" "Verify restored source closure" \
  "v174 rollback compatibility probes" "Run v174-compatible non-customer rollback smoke checks" \
  "v174 rollback attestation" "Build rollback attestation" \
  "v174 rollback credential evidence scan" "Fail if access credential leaked into rollback evidence" \
  "v174 verified rollback evidence upload" "Upload verified rollback evidence"

# v175 rollback authority preserves the live v175 source for subsequent protected releases; historical rollback lanes remain separate.
require_contains "$rollback_v175" 'ROLLBACK_TO_VERSION: "175"' "v175 rollback target version"
require_contains "$rollback_v175" 'ROLLBACK_TO_BUNDLE_SHA: 7ee2d17f3cc3a55788c061737015d8dc484bdafa4d31709cf3fd853322e980d4' "v175 rollback target bundle baseline"
require_contains "$rollback_v175" 'whatsapp-webhook-predeploy-v175.tar.gz' "v175 rollback source archive"
require_contains "$rollback_v175" 'whatsapp-webhook-predeploy-v175-source-manifest.json' "v175 captured source manifest"
require_contains "$rollback_v175" 'ROLLBACK_SOURCE_CLOSURE_SHA256' "v175 captured source closure binding"
require_contains "$rollback_v175" 'captured_source_closure_sha' "v175 captured source closure equality check"
require_regex "$rollback_v175" 'diff -u[[:space:]\\]*[[:space:]]*source-rollback-artifact/whatsapp-webhook-predeploy-v175-source-manifest.json[[:space:]\\]*[[:space:]]*expected-rollback-source-manifest.json' "captured/extracted v175 source equality"
reject_regex "$rollback_v175" 'click2apiWebhookAuth\.ts' "legacy v175 rollback dependency filename assertion"
require_contains "$rollback_v175" 'source_run_id:' "v175 source release run input"
require_contains "$rollback_v175" 'source_run_attempt:' "v175 source release attempt input"
require_contains "$rollback_v175" 'source_release_sha:' "v175 source release SHA input"
require_contains "$rollback_v175" '.path == ".github/workflows/whatsapp-webhook-production-release.yml"' "v175 forward workflow identity binding"
require_contains "$rollback_v175" 'Run v175-compatible non-customer rollback smoke checks' "v175-compatible rollback smoke step"
require_contains "$rollback_v175" 'test "$challenge_code" = "403"' "v175 rollback invalid challenge status"
require_contains "$rollback_v175" '401:signature_missing) ;;' "v175 rollback sole unauthenticated POST profile"
reject_regex "$rollback_v175" 'app_secret_not_configured' "v173-only unauthenticated POST tolerance in the v175 rollback"
require_contains "$rollback_v175" 'production-v175-known-baseline' "v175 rollback smoke profile"
require_contains "$rollback_v175" 'rollback-unauthenticated-post-status.txt' "v175 rollback observed POST status evidence"
require_contains "$rollback_v175" 'unauthenticated_post_status' "v175 rollback observed POST status attestation"
require_contains "$rollback_v175" 'unauthenticated_post_error' "v175 rollback observed POST error attestation"
require_contains "$rollback_v175" 'test "$options_code" = "204"' "v175 rollback OPTIONS status"
require_contains "$rollback_v175" 'preservedV175BundleSha256' "v175 preserved bundle attestation"
require_contains "$rollback_v175" 'deployedRollbackBundleSha256' "v175 deployed rollback bundle attestation"
require_contains "$rollback_v175" '.deployedRollbackBundleSha256 == .confirmedRollbackBundleSha256' "v175 rollback stable bundle assertion"
require_regex "$rollback_v175" 'diff -u[[:space:]\\]*[[:space:]]*rollback-evidence/expected-rollback-source-manifest.json[[:space:]\\]*[[:space:]]*live-rollback-source-manifest.json' "v175 rollback/live source equality"
require_order "$rollback_v175" \
  "v175 rollback request identity" "Validate rollback request identity and current main" \
  "v175 source release verification" "Verify source release run and resolve rollback artifact" \
  "v175 immutable rollback package validation" "Download and validate immutable rollback package" \
  "v175 expected rollback source manifest" "Build expected rollback source manifest" \
  "v175 preflight live state validation" "Verify exact live state to be rolled back" \
  "v175 rollback preflight attestation" "Build rollback preflight attestation" \
  "v175 normalized rollback package upload" "Upload normalized rollback package" \
  "v175 rollback package/live-state revalidation" "Revalidate rollback package and exact current live state" \
  "v175 final rollback live-state recheck" "Recheck unchanged current main and live state immediately before rollback" \
  "v175 named rollback deploy" "Execute named rollback only" \
  "v175 rollback metadata verification" "Verify rollback deployment metadata" \
  "v175 rollback bundle metadata confirmation" "Confirm stable rollback bundle metadata" \
  "v175 restored source closure verification" "Verify restored source closure" \
  "v175 rollback compatibility probes" "Run v175-compatible non-customer rollback smoke checks" \
  "v175 rollback attestation" "Build rollback attestation" \
  "v175 rollback credential evidence scan" "Fail if access credential leaked into rollback evidence" \
  "v175 verified rollback evidence upload" "Upload verified rollback evidence"

# v179 rollback authority preserves the live v179 source (Nov-14 governed release baseline) as a historical lane; historical rollback lanes remain separate.
require_contains "$rollback_v179" 'ROLLBACK_TO_VERSION: "179"' "v179 rollback target version"
require_contains "$rollback_v179" 'ROLLBACK_TO_BUNDLE_SHA: 90016f4bece97aa664acfa6976bf61e2d626120352385be4d6a38c0fe20a63bf' "v179 rollback target bundle baseline"
require_contains "$rollback_v179" 'whatsapp-webhook-predeploy-v179.tar.gz' "v179 rollback source archive"
require_contains "$rollback_v179" 'whatsapp-webhook-predeploy-v179-source-manifest.json' "v179 captured source manifest"
require_contains "$rollback_v179" 'ROLLBACK_SOURCE_CLOSURE_SHA256' "v179 captured source closure binding"
require_contains "$rollback_v179" 'captured_source_closure_sha' "v179 captured source closure equality check"
require_regex "$rollback_v179" 'diff -u[[:space:]\\]*[[:space:]]*source-rollback-artifact/whatsapp-webhook-predeploy-v179-source-manifest.json[[:space:]\\]*[[:space:]]*expected-rollback-source-manifest.json' "captured/extracted v179 source equality"
reject_regex "$rollback_v179" 'click2apiWebhookAuth\.ts' "legacy v179 rollback dependency filename assertion"
require_contains "$rollback_v179" 'source_run_id:' "v179 source release run input"
require_contains "$rollback_v179" '"$api/attempts/$SOURCE_RUN_ATTEMPT"' "v179 requested-attempt source run validation"
require_contains "$rollback_v179" '.conclusion == "cancelled"' "v179 recovery from a cancelled source run"
require_contains "$rollback_v179" 'id: failure_scan' "v179 failure diagnostics credential scan step"
require_contains "$rollback_v179" "if: failure() && steps.failure_scan.outcome == 'success'" "v179 failure upload gated on a clean credential scan"
validate_rollback_run_guards "$rollback_v179"
require_contains "$rollback_v179" 'source_run_attempt:' "v179 source release attempt input"
require_contains "$rollback_v179" 'source_release_sha:' "v179 source release SHA input"
require_contains "$rollback_v179" '.path == ".github/workflows/whatsapp-webhook-production-release.yml"' "v179 forward workflow identity binding"
require_contains "$rollback_v179" 'Run v179-compatible non-customer rollback smoke checks' "v179-compatible rollback smoke step"
require_contains "$rollback_v179" 'test "$challenge_code" = "403"' "v179 rollback invalid challenge status"
require_contains "$rollback_v179" '401:signature_missing) ;;' "v179 rollback sole unauthenticated POST profile"
reject_regex "$rollback_v179" 'app_secret_not_configured' "v173-only unauthenticated POST tolerance in the v179 rollback"
require_contains "$rollback_v179" 'production-v179-known-baseline' "v179 rollback smoke profile"
require_contains "$rollback_v179" 'rollback-unauthenticated-post-status.txt' "v179 rollback observed POST status evidence"
require_contains "$rollback_v179" 'unauthenticated_post_status' "v179 rollback observed POST status attestation"
require_contains "$rollback_v179" 'unauthenticated_post_error' "v179 rollback observed POST error attestation"
require_contains "$rollback_v179" 'test "$options_code" = "204"' "v179 rollback OPTIONS status"
require_contains "$rollback_v179" 'preservedV179BundleSha256' "v179 preserved bundle attestation"
require_contains "$rollback_v179" 'deployedRollbackBundleSha256' "v179 deployed rollback bundle attestation"
require_contains "$rollback_v179" '.deployedRollbackBundleSha256 == .confirmedRollbackBundleSha256' "v179 rollback stable bundle assertion"
require_regex "$rollback_v179" 'diff -u[[:space:]\\]*[[:space:]]*rollback-evidence/expected-rollback-source-manifest.json[[:space:]\\]*[[:space:]]*live-rollback-source-manifest.json' "v179 rollback/live source equality"
require_order "$rollback_v179" \
  "v179 rollback request identity" "Validate rollback request identity and current main" \
  "v179 source release verification" "Verify source release run and resolve rollback artifact" \
  "v179 immutable rollback package validation" "Download and validate immutable rollback package" \
  "v179 expected rollback source manifest" "Build expected rollback source manifest" \
  "v179 preflight live state validation" "Verify exact live state to be rolled back" \
  "v179 rollback preflight attestation" "Build rollback preflight attestation" \
  "v179 normalized rollback package upload" "Upload normalized rollback package" \
  "v179 rollback package/live-state revalidation" "Revalidate rollback package and exact current live state" \
  "v179 final rollback live-state recheck" "Recheck unchanged current main and live state immediately before rollback" \
  "v179 named rollback deploy" "Execute named rollback only" \
  "v179 rollback metadata verification" "Verify rollback deployment metadata" \
  "v179 rollback bundle metadata confirmation" "Confirm stable rollback bundle metadata" \
  "v179 restored source closure verification" "Verify restored source closure" \
  "v179 rollback compatibility probes" "Run v179-compatible non-customer rollback smoke checks" \
  "v179 rollback attestation" "Build rollback attestation" \
  "v179 rollback credential evidence scan" "Fail if access credential leaked into rollback evidence" \
  "v179 verified rollback evidence upload" "Upload verified rollback evidence"

# v196 rollback authority preserves the live v196 source (7 Dec 2026 governed release) for the next protected release; historical rollback lanes remain separate.
require_contains "$rollback_v196" 'ROLLBACK_TO_VERSION: "196"' "v196 rollback target version"
require_contains "$rollback_v196" 'ROLLBACK_TO_BUNDLE_SHA: 086c494e2a43cb1c6b7ddf7027b7ee9ae7221dc40eec65c4adbd5891d270f195' "v196 rollback target bundle baseline"
require_contains "$rollback_v196" 'whatsapp-webhook-predeploy-v196.tar.gz' "v196 rollback source archive"
require_contains "$rollback_v196" 'whatsapp-webhook-predeploy-v196-source-manifest.json' "v196 captured source manifest"
require_contains "$rollback_v196" 'ROLLBACK_SOURCE_CLOSURE_SHA256' "v196 captured source closure binding"
require_contains "$rollback_v196" 'captured_source_closure_sha' "v196 captured source closure equality check"
require_regex "$rollback_v196" 'diff -u[[:space:]\\]*[[:space:]]*source-rollback-artifact/whatsapp-webhook-predeploy-v196-source-manifest.json[[:space:]\\]*[[:space:]]*expected-rollback-source-manifest.json' "captured/extracted v196 source equality"
reject_regex "$rollback_v196" 'click2apiWebhookAuth\.ts' "legacy v196 rollback dependency filename assertion"
require_contains "$rollback_v196" 'source_run_id:' "v196 source release run input"
require_contains "$rollback_v196" '"$api/attempts/$SOURCE_RUN_ATTEMPT"' "v196 requested-attempt source run validation"
require_contains "$rollback_v196" '.conclusion == "cancelled"' "v196 recovery from a cancelled source run"
require_contains "$rollback_v196" 'id: failure_scan' "v196 failure diagnostics credential scan step"
require_contains "$rollback_v196" "if: failure() && steps.failure_scan.outcome == 'success'" "v196 failure upload gated on a clean credential scan"
validate_rollback_run_guards "$rollback_v196"
require_contains "$rollback_v196" '.head_branch == "main"' "v196 source run on protected main"
require_contains "$rollback_v196" 'git merge-base --is-ancestor "$SOURCE_RELEASE_SHA" refs/remotes/origin/main' "v196 source release ancestry"
require_contains "$rollback_v196" 'name: ${{ needs.preflight.outputs.package_name }}' "v196 retry-safe rollback package"
require_contains "$rollback_v196" 'source_run_attempt:' "v196 source release attempt input"
require_contains "$rollback_v196" 'source_release_sha:' "v196 source release SHA input"
require_contains "$rollback_v196" '.path == ".github/workflows/whatsapp-webhook-production-release.yml"' "v196 forward workflow identity binding"
require_contains "$rollback_v196" 'Run v196-compatible non-customer rollback smoke checks' "v196-compatible rollback smoke step"
require_contains "$rollback_v196" 'test "$challenge_code" = "403"' "v196 rollback invalid challenge status"
require_contains "$rollback_v196" '401:signature_missing) ;;' "v196 rollback sole unauthenticated POST profile"
reject_regex "$rollback_v196" 'app_secret_not_configured' "v173-only unauthenticated POST tolerance in the v196 rollback"
require_contains "$rollback_v196" 'production-v196-known-baseline' "v196 rollback smoke profile"
require_contains "$rollback_v196" 'rollback-unauthenticated-post-status.txt' "v196 rollback observed POST status evidence"
require_contains "$rollback_v196" 'unauthenticated_post_status' "v196 rollback observed POST status attestation"
require_contains "$rollback_v196" 'unauthenticated_post_error' "v196 rollback observed POST error attestation"
require_contains "$rollback_v196" 'test "$options_code" = "204"' "v196 rollback OPTIONS status"
require_contains "$rollback_v196" 'preservedV196BundleSha256' "v196 preserved bundle attestation"
require_contains "$rollback_v196" 'deployedRollbackBundleSha256' "v196 deployed rollback bundle attestation"
require_contains "$rollback_v196" '.deployedRollbackBundleSha256 == .confirmedRollbackBundleSha256' "v196 rollback stable bundle assertion"
require_regex "$rollback_v196" 'diff -u[[:space:]\\]*[[:space:]]*rollback-evidence/expected-rollback-source-manifest.json[[:space:]\\]*[[:space:]]*live-rollback-source-manifest.json' "v196 rollback/live source equality"
require_order "$rollback_v196" \
  "v196 rollback request identity" "Validate rollback request identity and current main" \
  "v196 source release verification" "Verify source release run and resolve rollback artifact" \
  "v196 immutable rollback package validation" "Download and validate immutable rollback package" \
  "v196 expected rollback source manifest" "Build expected rollback source manifest" \
  "v196 preflight live state validation" "Verify exact live state to be rolled back" \
  "v196 rollback preflight attestation" "Build rollback preflight attestation" \
  "v196 normalized rollback package upload" "Upload normalized rollback package" \
  "v196 rollback package/live-state revalidation" "Revalidate rollback package and exact current live state" \
  "v196 final rollback live-state recheck" "Recheck unchanged current main and live state immediately before rollback" \
  "v196 named rollback deploy" "Execute named rollback only" \
  "v196 rollback metadata verification" "Verify rollback deployment metadata" \
  "v196 rollback bundle metadata confirmation" "Confirm stable rollback bundle metadata" \
  "v196 restored source closure verification" "Verify restored source closure" \
  "v196 rollback compatibility probes" "Run v196-compatible non-customer rollback smoke checks" \
  "v196 rollback attestation" "Build rollback attestation" \
  "v196 rollback credential evidence scan" "Fail if access credential leaked into rollback evidence" \
  "v196 verified rollback evidence upload" "Upload verified rollback evidence"

# v198 rollback authority preserves the live v198 source (7 Dec 2026 governed release) for the next protected release; historical rollback lanes remain separate.
require_contains "$rollback_v198" 'ROLLBACK_TO_VERSION: "198"' "v198 rollback target version"
require_contains "$rollback_v198" 'ROLLBACK_TO_BUNDLE_SHA: 874ee1017c0553060dc8066fa21dd4cf6eb3436d35b584f48f3c7ee8ff8b504b' "v198 rollback target bundle baseline"
require_contains "$rollback_v198" 'whatsapp-webhook-predeploy-v198.tar.gz' "v198 rollback source archive"
require_contains "$rollback_v198" 'whatsapp-webhook-predeploy-v198-source-manifest.json' "v198 captured source manifest"
require_contains "$rollback_v198" 'ROLLBACK_SOURCE_CLOSURE_SHA256' "v198 captured source closure binding"
require_contains "$rollback_v198" 'captured_source_closure_sha' "v198 captured source closure equality check"
require_regex "$rollback_v198" 'diff -u[[:space:]\\]*[[:space:]]*source-rollback-artifact/whatsapp-webhook-predeploy-v198-source-manifest.json[[:space:]\\]*[[:space:]]*expected-rollback-source-manifest.json' "captured/extracted v198 source equality"
reject_regex "$rollback_v198" 'click2apiWebhookAuth\.ts' "legacy v198 rollback dependency filename assertion"
require_contains "$rollback_v198" 'source_run_id:' "v198 source release run input"
require_contains "$rollback_v198" '"$api/attempts/$SOURCE_RUN_ATTEMPT"' "v198 requested-attempt source run validation"
require_contains "$rollback_v198" '.conclusion == "cancelled"' "v198 recovery from a cancelled source run"
require_contains "$rollback_v198" 'id: failure_scan' "v198 failure diagnostics credential scan step"
require_contains "$rollback_v198" "if: failure() && steps.failure_scan.outcome == 'success'" "v198 failure upload gated on a clean credential scan"
validate_rollback_run_guards "$rollback_v198"
require_contains "$rollback_v198" '.head_branch == "main"' "v198 source run on protected main"
require_contains "$rollback_v198" 'git merge-base --is-ancestor "$SOURCE_RELEASE_SHA" refs/remotes/origin/main' "v198 source release ancestry"
require_contains "$rollback_v198" 'name: ${{ needs.preflight.outputs.package_name }}' "v198 retry-safe rollback package"
require_contains "$rollback_v198" 'source_run_attempt:' "v198 source release attempt input"
require_contains "$rollback_v198" 'source_release_sha:' "v198 source release SHA input"
require_contains "$rollback_v198" '.path == ".github/workflows/whatsapp-webhook-production-release.yml"' "v198 forward workflow identity binding"
require_contains "$rollback_v198" 'Run v198-compatible non-customer rollback smoke checks' "v198-compatible rollback smoke step"
require_contains "$rollback_v198" 'test "$challenge_code" = "403"' "v198 rollback invalid challenge status"
require_contains "$rollback_v198" '401:signature_missing) ;;' "v198 rollback sole unauthenticated POST profile"
reject_regex "$rollback_v198" 'app_secret_not_configured' "v173-only unauthenticated POST tolerance in the v198 rollback"
require_contains "$rollback_v198" 'production-v198-known-baseline' "v198 rollback smoke profile"
require_contains "$rollback_v198" 'rollback-unauthenticated-post-status.txt' "v198 rollback observed POST status evidence"
require_contains "$rollback_v198" 'unauthenticated_post_status' "v198 rollback observed POST status attestation"
require_contains "$rollback_v198" 'unauthenticated_post_error' "v198 rollback observed POST error attestation"
require_contains "$rollback_v198" 'test "$options_code" = "204"' "v198 rollback OPTIONS status"
require_contains "$rollback_v198" 'preservedV198BundleSha256' "v198 preserved bundle attestation"
require_contains "$rollback_v198" 'deployedRollbackBundleSha256' "v198 deployed rollback bundle attestation"
require_contains "$rollback_v198" '.deployedRollbackBundleSha256 == .confirmedRollbackBundleSha256' "v198 rollback stable bundle assertion"
require_regex "$rollback_v198" 'diff -u[[:space:]\\]*[[:space:]]*rollback-evidence/expected-rollback-source-manifest.json[[:space:]\\]*[[:space:]]*live-rollback-source-manifest.json' "v198 rollback/live source equality"
require_order "$rollback_v198" \
  "v198 rollback request identity" "Validate rollback request identity and current main" \
  "v198 source release verification" "Verify source release run and resolve rollback artifact" \
  "v198 immutable rollback package validation" "Download and validate immutable rollback package" \
  "v198 expected rollback source manifest" "Build expected rollback source manifest" \
  "v198 preflight live state validation" "Verify exact live state to be rolled back" \
  "v198 rollback preflight attestation" "Build rollback preflight attestation" \
  "v198 normalized rollback package upload" "Upload normalized rollback package" \
  "v198 rollback package/live-state revalidation" "Revalidate rollback package and exact current live state" \
  "v198 final rollback live-state recheck" "Recheck unchanged current main and live state immediately before rollback" \
  "v198 named rollback deploy" "Execute named rollback only" \
  "v198 rollback metadata verification" "Verify rollback deployment metadata" \
  "v198 rollback bundle metadata confirmation" "Confirm stable rollback bundle metadata" \
  "v198 restored source closure verification" "Verify restored source closure" \
  "v198 rollback compatibility probes" "Run v198-compatible non-customer rollback smoke checks" \
  "v198 rollback attestation" "Build rollback attestation" \
  "v198 rollback credential evidence scan" "Fail if access credential leaked into rollback evidence" \
  "v198 verified rollback evidence upload" "Upload verified rollback evidence"

# v199 rollback authority preserves the live v199 source (28 Dec 2026 governed release) for the next protected release; historical rollback lanes remain separate.
require_contains "$rollback_v199" 'ROLLBACK_TO_VERSION: "199"' "v199 rollback target version"
require_contains "$rollback_v199" 'ROLLBACK_TO_BUNDLE_SHA: d3b7f7e583548b49f58c21eb612937c3fad65abe42ebc03317fe25969f0f98bb' "v199 rollback target bundle baseline"
require_contains "$rollback_v199" 'whatsapp-webhook-predeploy-v199.tar.gz' "v199 rollback source archive"
require_contains "$rollback_v199" 'whatsapp-webhook-predeploy-v199-source-manifest.json' "v199 captured source manifest"
require_contains "$rollback_v199" 'ROLLBACK_SOURCE_CLOSURE_SHA256' "v199 captured source closure binding"
require_contains "$rollback_v199" 'captured_source_closure_sha' "v199 captured source closure equality check"
require_regex "$rollback_v199" 'diff -u[[:space:]\\]*[[:space:]]*source-rollback-artifact/whatsapp-webhook-predeploy-v199-source-manifest.json[[:space:]\\]*[[:space:]]*expected-rollback-source-manifest.json' "captured/extracted v199 source equality"
reject_regex "$rollback_v199" 'click2apiWebhookAuth\.ts' "legacy v199 rollback dependency filename assertion"
require_contains "$rollback_v199" 'source_run_id:' "v199 source release run input"
require_contains "$rollback_v199" '"$api/attempts/$SOURCE_RUN_ATTEMPT"' "v199 requested-attempt source run validation"
require_contains "$rollback_v199" '.conclusion == "cancelled"' "v199 recovery from a cancelled source run"
require_contains "$rollback_v199" 'id: failure_scan' "v199 failure diagnostics credential scan step"
require_contains "$rollback_v199" "if: failure() && steps.failure_scan.outcome == 'success'" "v199 failure upload gated on a clean credential scan"
validate_rollback_run_guards "$rollback_v199"
require_contains "$rollback_v199" '.head_branch == "main"' "v199 source run on protected main"
require_contains "$rollback_v199" 'git merge-base --is-ancestor "$SOURCE_RELEASE_SHA" refs/remotes/origin/main' "v199 source release ancestry"
require_contains "$rollback_v199" 'name: ${{ needs.preflight.outputs.package_name }}' "v199 retry-safe rollback package"
require_contains "$rollback_v199" 'source_run_attempt:' "v199 source release attempt input"
require_contains "$rollback_v199" 'source_release_sha:' "v199 source release SHA input"
require_contains "$rollback_v199" '.path == ".github/workflows/whatsapp-webhook-production-release.yml"' "v199 forward workflow identity binding"
require_contains "$rollback_v199" 'Run v199-compatible non-customer rollback smoke checks' "v199-compatible rollback smoke step"
require_contains "$rollback_v199" 'test "$challenge_code" = "403"' "v199 rollback invalid challenge status"
require_contains "$rollback_v199" '401:signature_missing) ;;' "v199 rollback sole unauthenticated POST profile"
reject_regex "$rollback_v199" 'app_secret_not_configured' "v173-only unauthenticated POST tolerance in the v199 rollback"
require_contains "$rollback_v199" 'production-v199-known-baseline' "v199 rollback smoke profile"
require_contains "$rollback_v199" 'rollback-unauthenticated-post-status.txt' "v199 rollback observed POST status evidence"
require_contains "$rollback_v199" 'unauthenticated_post_status' "v199 rollback observed POST status attestation"
require_contains "$rollback_v199" 'unauthenticated_post_error' "v199 rollback observed POST error attestation"
require_contains "$rollback_v199" 'test "$options_code" = "204"' "v199 rollback OPTIONS status"
require_contains "$rollback_v199" 'preservedV199BundleSha256' "v199 preserved bundle attestation"
require_contains "$rollback_v199" 'deployedRollbackBundleSha256' "v199 deployed rollback bundle attestation"
require_contains "$rollback_v199" '.deployedRollbackBundleSha256 == .confirmedRollbackBundleSha256' "v199 rollback stable bundle assertion"
require_regex "$rollback_v199" 'diff -u[[:space:]\\]*[[:space:]]*rollback-evidence/expected-rollback-source-manifest.json[[:space:]\\]*[[:space:]]*live-rollback-source-manifest.json' "v199 rollback/live source equality"
require_order "$rollback_v199" \
  "v199 rollback request identity" "Validate rollback request identity and current main" \
  "v199 source release verification" "Verify source release run and resolve rollback artifact" \
  "v199 immutable rollback package validation" "Download and validate immutable rollback package" \
  "v199 expected rollback source manifest" "Build expected rollback source manifest" \
  "v199 preflight live state validation" "Verify exact live state to be rolled back" \
  "v199 rollback preflight attestation" "Build rollback preflight attestation" \
  "v199 normalized rollback package upload" "Upload normalized rollback package" \
  "v199 rollback package/live-state revalidation" "Revalidate rollback package and exact current live state" \
  "v199 final rollback live-state recheck" "Recheck unchanged current main and live state immediately before rollback" \
  "v199 named rollback deploy" "Execute named rollback only" \
  "v199 rollback metadata verification" "Verify rollback deployment metadata" \
  "v199 rollback bundle metadata confirmation" "Confirm stable rollback bundle metadata" \
  "v199 restored source closure verification" "Verify restored source closure" \
  "v199 rollback compatibility probes" "Run v199-compatible non-customer rollback smoke checks" \
  "v199 rollback attestation" "Build rollback attestation" \
  "v199 rollback credential evidence scan" "Fail if access credential leaked into rollback evidence" \
  "v199 verified rollback evidence upload" "Upload verified rollback evidence"

require_contains "$ownership" "Governed release plan:" "ownership release plan"
require_contains "$ownership" "whatsapp-webhook-production-release.yml" "ownership forward release workflow"
require_contains "$ownership" "whatsapp-webhook-production-rollback.yml" "ownership rollback workflow"
require_contains "$ownership" "whatsapp-webhook-production-rollback-v168.yml" "ownership v168 rollback workflow"
require_contains "$ownership" "whatsapp-webhook-production-rollback-v173.yml" "ownership v173 rollback workflow"
require_contains "$ownership" "whatsapp-webhook-production-rollback-v174.yml" "ownership v174 rollback workflow"
require_contains "$ownership" "whatsapp-webhook-production-rollback-v175.yml" "ownership v175 rollback workflow"
require_contains "$ownership" "whatsapp-webhook-production-rollback-v179.yml" "ownership v179 rollback workflow"
require_contains "$ownership" "whatsapp-webhook-production-rollback-v196.yml" "ownership v196 rollback workflow"
require_contains "$ownership" "whatsapp-webhook-production-rollback-v198.yml" "ownership v198 rollback workflow"
require_contains "$ownership" "whatsapp-webhook-production-rollback-v199.yml" "ownership v199 rollback workflow"

bash -n "$manifest_test"
bash -n "$governance_regression_test"
python3 -m py_compile "$manifest"
bash "$governance_regression_test"

echo "WhatsApp webhook production release governance passed."
fi
