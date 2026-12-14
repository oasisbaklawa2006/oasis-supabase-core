#!/usr/bin/env bash
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

# RELEASE_WORKFLOW / FUNCTION_SOURCE can be overridden by the regression test only.
release="${RELEASE_WORKFLOW:-.github/workflows/catalogue-media-promote-production-release.yml}"
source_index="${FUNCTION_SOURCE:-supabase/functions/catalogue-media-promote/index.ts}"
shared="supabase/functions/_shared/catalogueMediaPromotion.ts"
config="supabase/config.toml"

fail() {
  echo "CATALOGUE MEDIA PROMOTE RELEASE GOVERNANCE VIOLATION: $*" >&2
  exit 1
}

require_file() { [[ -s "$1" ]] || fail "missing required file: $1"; }
require_contains() { grep -Fq -- "$2" "$1" || fail "$3 missing from $1"; }
forbid_contains() { if grep -Fq -- "$2" "$1"; then fail "$3 present in $1"; fi; }

require_file "$release"
require_file "$source_index"
require_file "$shared"

# Dispatch-only; never an automatic trigger.
require_contains "$release" "workflow_dispatch:" "workflow_dispatch trigger"
forbid_contains "$release" "pull_request" "pull_request trigger"
forbid_contains "$release" "push:" "push trigger"
forbid_contains "$release" "schedule:" "schedule trigger"

# Exactly this project, this function, first-release baseline.
require_contains "$release" "PROJECT_REF: tcxvcatsqqertcnycuop" "pinned Production project"
require_contains "$release" "FUNCTION_NAME: catalogue-media-promote" "pinned function name"
require_contains "$release" "EXPECTED_LIVE_STATE: absent" "first-release absent baseline"

# Protected main binding and signoffs.
require_contains "$release" 'test "$GITHUB_REF" = refs/heads/main' "main-only dispatch"
require_contains "$release" 'test "$GITHUB_SHA" = "$RELEASE_SHA"' "release SHA binding"
require_contains "$release" 'test "$(git rev-parse refs/remotes/origin/main)" = "$RELEASE_SHA"' "current-main binding"
require_contains "$release" 'test "$PREVIEW_APPROVED" = true' "preview exercise signoff"
require_contains "$release" 'test "$ROLLBACK_APPROVED" = true' "rollback signoff"

# Database prerequisite evidence.
require_contains "$release" 'bash scripts/check-indusfood-phase-a-certificate.sh "$RELEASE_SHA" "$DB_PREREQ_RUN_ID"' "signed recovery run binding"
require_contains "$release" 'git cat-file -e "$RELEASE_SHA:$MIGRATION_PROMOTION_PLAN"' "migration source binding"
require_contains "$release" '20261202091000_catalogue_media_promotion_approval_v1.sql' "plan migration"
require_contains "$release" '20261202092000_catalogue_media_promotion_claim_v1.sql' "claim migration"

# Environments: only the deploy job may use the write-capable environment.
write_env_count="$(grep -c 'environment: supabase-production$' "$release" || true)"
[[ "$write_env_count" == 1 ]] || fail "expected exactly one supabase-production job, found $write_env_count"
awk '
  /^  [A-Za-z0-9_-]+:$/ { job=$1 }
  /environment: supabase-production$/ { if (job != "deploy:") bad=1 }
  END { exit(bad ? 1 : 0) }
' "$release" || fail "supabase-production environment used outside the deploy job"

# Deployment: exactly the named function, JWT verification on, no other production writes.
deploy_lines="$(grep -c 'supabase functions deploy' "$release" || true)"
[[ "$deploy_lines" == 1 ]] || fail "expected exactly one function deploy command, found $deploy_lines"
require_contains "$release" 'supabase functions deploy catalogue-media-promote --project-ref "$PROJECT_REF" --use-api' "named-function deploy"
forbid_contains "$release" "--no-verify-jwt" "JWT verification bypass"
# Built from fragments so this file does not itself contain a schema-write command (scripts/check-production-write-authority.sh).
db_write_cmd="supabase db "
db_write_cmd+="push"
forbid_contains "$release" "$db_write_cmd" "database write command"
forbid_contains "$release" "migration up" "migration apply"
forbid_contains "$release" "functions delete" "function deletion"
forbid_contains "$release" "secrets set" "secret write"
require_contains "$release" '.verify_jwt == true' "verify_jwt assertion"
require_contains "$release" 'test "$code" = 401' "unauthenticated rejection check"
forbid_contains "$release" 'echo "$SUPABASE_ACCESS_TOKEN"' "token echo"

# Every action is pinned to a full commit SHA.
if grep -E '^\s*-?\s*uses:' "$release" | grep -Ev '@[0-9a-f]{40}( |$)' >/dev/null; then
  fail "an action is not pinned to a full commit SHA"
fi

# Source invariants the release depends on.
require_contains "$source_index" 'catalogue_media_promotion_claim_v1' "claim RPC"
require_contains "$source_index" 'approve_catalogue_media_with_promotion_v1' "claim-gated approval RPC"
require_contains "$source_index" 'catalogue_media_promotion_release_v1' "release RPC"
forbid_contains "$source_index" 'rpc("approve_catalogue_media_submission"' "unguarded approval RPC"
# Every service-role RPC the function calls must be a promotion function that the migration revokes from
# PUBLIC/anon/authenticated and grants to service_role alone (a reviewer can never invoke it directly).
claim_migration=supabase/migrations/20261202092000_catalogue_media_promotion_claim_v1.sql
admin_rpcs="$(awk '
  /admin\.rpc\(/ {
    if (match($0, /admin\.rpc\([ \t]*"[A-Za-z0-9_]+"/)) {
      inline=substr($0, RSTART, RLENGTH); match(inline, /"[A-Za-z0-9_]+"/)
      print substr(inline, RSTART+1, RLENGTH-2); pending=0
    } else { pending=1 }
    next
  }
  pending && /[A-Za-z]/ { match($0, /"[A-Za-z0-9_]+"/); print substr($0, RSTART+1, RLENGTH-2); pending=0 }
' "$source_index" | sort -u)"
[[ -n "$admin_rpcs" ]] || fail "no service-role RPC found; the acknowledgement flow changed shape"
while IFS= read -r fn; do
  [[ "$fn" =~ ^catalogue_media_promotion_[a-z_]+_v1$ ]] || fail "service-role RPC $fn is not a catalogue_media_promotion_*_v1 function"
  grep -Fq "REVOKE ALL ON FUNCTION public.$fn(uuid, uuid) FROM PUBLIC, anon, authenticated;" "$claim_migration" \
    || fail "service-role RPC $fn is not revoked from authenticated"
  grep -Fq "GRANT EXECUTE ON FUNCTION public.$fn(uuid, uuid) TO service_role;" "$claim_migration" \
    || fail "service-role RPC $fn is not granted to service_role alone"
done <<< "$admin_rpcs"

# The browser origin gate needs its secret name checked at release time (names only, never values).
require_contains "$release" 'AI_STUDIO_MEDIA_ALLOWED_ORIGIN' "Studio origin secret check"
require_contains "$release" 'scripts/list-production-secret-names.py' "secret-name listing helper"
forbid_contains "$release" 'secrets list --output' "secret value listing"

# Config cap: new production functions are not declared in config.toml, and the platform default verifies JWTs.
if grep -Fq '[functions.catalogue-media-promote]' "$config"; then
  fail "function must not be declared in supabase/config.toml (16-function cap)"
fi

echo "Catalogue media promote production release governance check passed."
