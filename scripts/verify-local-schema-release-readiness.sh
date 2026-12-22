#!/usr/bin/env bash
# Canonical local release-readiness gate shared by PR CI and production
# preflight. It proves the exact checked-out Core commit can rebuild from zero,
# that both semantic manifest queries compile against the real replayed catalog,
# that pgTAP contracts pass, and that database lint is clean. This script never
# accepts or uses a production database URL.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

public_manifest_sql="${PUBLIC_SCHEMA_MANIFEST_SQL:-scripts/sql/public-schema-semantic-manifest.sql}"
platform_manifest_sql="${PLATFORM_SCHEMA_MANIFEST_SQL:-scripts/sql/platform-schema-semantic-manifest.sql}"
start_log="${LOCAL_SCHEMA_START_LOG:-/tmp/supabase-start.log}"
start_sanitized_log="${LOCAL_SCHEMA_START_SANITIZED_LOG:-/tmp/supabase-start-sanitized.log}"
manifest_output="${LOCAL_SCHEMA_MANIFEST_OUTPUT:-/tmp/canonical-schema-semantic.manifest}"
test_log="${LOCAL_SCHEMA_TEST_LOG:-/tmp/supabase-test.log}"
lint_log="${LOCAL_SCHEMA_LINT_LOG:-/tmp/supabase-lint.log}"

fail() {
  echo "LOCAL_SCHEMA_RELEASE_READINESS_FAILURE: $*" >&2
  exit 1
}

command -v supabase >/dev/null 2>&1 || fail 'supabase CLI is not available'
command -v psql >/dev/null 2>&1 || fail 'psql is not available'
[[ -f "$public_manifest_sql" ]] || fail "public semantic manifest SQL is missing: $public_manifest_sql"
[[ -f "$platform_manifest_sql" ]] || fail "platform semantic manifest SQL is missing: $platform_manifest_sql"

sanitize_log() {
  local source="$1" target="$2"
  sed -E \
    -e 's|(postgres(ql)?://[^:[:space:]]+:)[^@[:space:]]+@|\1[REDACTED]@|g' \
    -e 's/(key|token|password|secret|jwt)[^[:space:]]*[[:space:]]*[:=][[:space:]]*[^[:space:]]+/\1=[REDACTED]/gi' \
    "$source" > "$target" 2>/dev/null || true
}

assert_loopback_postgres_url() {
  local url="$1" authority hostport host
  [[ "$url" =~ ^postgres(ql)?:// ]] || fail 'local DB_URL is not a PostgreSQL URL'
  authority="${url#*://}"
  authority="${authority%%/*}"
  [[ -n "$authority" ]] || fail 'local DB_URL has no authority'
  hostport="${authority##*@}"
  [[ -n "$hostport" ]] || fail 'local DB_URL has no host'
  if [[ "$hostport" == \[*\]* ]]; then
    host="${hostport#\[}"
    host="${host%%\]*}"
  else
    host="${hostport%%:*}"
  fi
  case "$host" in
    127.0.0.1|localhost|::1) ;;
    *) fail 'local DB_URL authority host is not loopback-local' ;;
  esac
}

# A failed start may leave partial containers. Never destroy an existing
# local stack if this invocation fails before attempting to start anything.
LOCAL_SUPABASE_START_ATTEMPTED=0
cleanup() {
  if [[ "$LOCAL_SUPABASE_START_ATTEMPTED" -eq 1 ]]; then
    supabase stop --no-backup >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

: > "$start_log"
: > "$start_sanitized_log"
: > "$manifest_output"
: > "$test_log"
: > "$lint_log"

# supabase start performs an initial migration replay while bringing up the
# pinned local stack. A second explicit reset below proves clean replay again
# after all services are available.
# shellcheck source=scripts/lib/local-supabase-start.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/local-supabase-start.sh"
if ! local_supabase_start_bounded "$start_log" "$start_sanitized_log"; then
  sanitize_log "$start_log" "$start_sanitized_log"
  fail "$LOCAL_SUPABASE_START_FAILURE_REASON"
fi
sanitize_log "$start_log" "$start_sanitized_log"

echo 'LOCAL_SCHEMA_RELEASE_READINESS: local stack started.'

if ! supabase db reset --local; then
  fail 'zero-state migration replay failed'
fi

echo 'LOCAL_SCHEMA_RELEASE_READINESS: zero-state replay passed.'

status_env_raw="$(supabase status -o env 2>/dev/null)" || fail 'could not read local Supabase status'
local_db_url="$(printf '%s\n' "$status_env_raw" | awk -F= '$1 == "DB_URL" { sub(/^DB_URL=/, ""); print; exit }')"
local_db_url="${local_db_url#\"}"
local_db_url="${local_db_url%\"}"
[[ -n "$local_db_url" ]] || fail 'Supabase status did not provide DB_URL'
assert_loopback_postgres_url "$local_db_url"
unset status_env_raw

if ! PGCONNECT_TIMEOUT=10 PGAPPNAME='oasis-local-release-readiness' \
  psql "$local_db_url" -X -A -t -q -v ON_ERROR_STOP=1 \
    -f "$public_manifest_sql" \
    -f "$platform_manifest_sql" \
    > "$manifest_output"; then
  fail 'semantic manifest SQL failed against real replayed catalog'
fi

[[ -s "$manifest_output" ]] || fail 'semantic manifest execution returned no rows'
grep -Eq '"kind"[[:space:]]*:[[:space:]]*"table"' "$manifest_output" \
  || fail 'semantic manifest is missing public table rows'
grep -Eq '"kind"[[:space:]]*:[[:space:]]*"storage_bucket"' "$manifest_output" \
  || fail 'semantic manifest is missing governed storage bucket rows'

echo "LOCAL_SCHEMA_RELEASE_READINESS: semantic manifests compiled ($(wc -l < "$manifest_output") rows)."

if ! DB_URL="$local_db_url" bash scripts/test-dispatch-finalization-two-session-race.sh; then
  fail 'dispatch finalization two-session race harness failed'
fi

echo 'LOCAL_SCHEMA_RELEASE_READINESS: dispatch finalization two-session race passed.'

if ! DB_URL="$local_db_url" bash scripts/test-oa-fin-pay-002-credit-expiry-two-session.sh; then
  fail 'OA-FIN-PAY-002 credit expiry two-session gate race failed'
fi

echo 'LOCAL_SCHEMA_RELEASE_READINESS: OA-FIN-PAY-002 credit expiry two-session gate race passed.'

if ! DB_URL="$local_db_url" bash scripts/test-catalogue-source-staging-two-session-race.sh; then
  fail 'catalogue source staging two-session race harness failed'
fi

echo 'LOCAL_SCHEMA_RELEASE_READINESS: catalogue source staging two-session race passed.'

if ! DB_URL="$local_db_url" bash scripts/test-trace-reprint-two-session-race.sh; then
  fail 'trace reprint two-session race harness failed'
fi

echo 'LOCAL_SCHEMA_RELEASE_READINESS: trace reprint two-session race passed.'

if ! DB_URL="$local_db_url" bash scripts/test-whatsapp-packet-ai-claim-two-session-race.sh; then
  fail 'WhatsApp packet-AI canonical claim two-session race harness failed'
fi

echo 'LOCAL_SCHEMA_RELEASE_READINESS: WhatsApp packet-AI canonical claim two-session race passed.'

if ! DB_URL="$local_db_url" bash scripts/test-whatsapp-packet-ai-retry-two-session-race.sh; then
  fail 'WhatsApp packet-AI bounded retry two-session race harness failed'
fi

echo 'LOCAL_SCHEMA_RELEASE_READINESS: WhatsApp packet-AI bounded retry two-session race passed.'

set +e
set -o pipefail
supabase test db 2>&1 | tee "$test_log"
test_status=${PIPESTATUS[0]}
set +o pipefail
set -e
[[ "$test_status" -eq 0 ]] || fail 'database contract tests failed'

echo 'LOCAL_SCHEMA_RELEASE_READINESS: pgTAP contracts passed.'

# Rehearse the actual #745 migration against explicitly seeded drift on the
# already validated loopback disposable database. All commands use one psql
# session and transaction; rollback is explicit and ON_ERROR_STOP fails closed.
if ! PGCONNECT_TIMEOUT=10 PGAPPNAME='oasis-local-bom-revoke-rehearsal' \
  psql "$local_db_url" -X -q -v ON_ERROR_STOP=1 \
    -f scripts/sql/rehearse-catalogue-bom-submit-revoke-v1.sql \
    -f supabase/migrations/20261222120000_revoke_contributor_bom_submit_v1.sql \
    -c 'SELECT pg_temp.assert_bom_revoke_rehearsal();' \
    -f supabase/migrations/20261222120000_revoke_contributor_bom_submit_v1.sql \
    -c 'SELECT pg_temp.assert_bom_revoke_rehearsal();' \
    -c 'ROLLBACK;'; then
  fail 'catalogue contributor BOM grant revoke rehearsal failed'
fi

echo 'LOCAL_SCHEMA_RELEASE_READINESS: catalogue contributor BOM revoke rehearsal passed.'

if ! DB_URL="$local_db_url" bash scripts/test-oasis-drift-watch-ro-local-replay.sh; then
  fail 'oasis_drift_watch_ro local replay privilege harness failed'
fi

echo 'LOCAL_SCHEMA_RELEASE_READINESS: oasis_drift_watch_ro local replay passed.'

# The race evidence is intentionally retained until the pgTAP suite consumes it.
# Clean both harness-only tables afterward so repeated readiness runs are isolated.
if ! PGCONNECT_TIMEOUT=10 PGOPTIONS='-c lock_timeout=5s -c statement_timeout=60s' \
  psql "$local_db_url" -X -A -t -q -v ON_ERROR_STOP=1 \
    -c 'DROP TABLE IF EXISTS public.md0802_two_session_race_evidence, public.md0802_two_session_race_coord, public.wa_packet_ai_claim_race_evidence;' \
    >/dev/null; then
  fail 'dispatch finalization two-session race cleanup failed'
fi

# Reuse the already-running disposable localhost Supabase stack for a genuine
# GoTrue -> PostgREST checkout proof. This test must never contact production.
# Run after pgTAP and race checks to keep their fixtures independent.
if ! LOCAL_CERT_EXPECTED_DB_URL="$local_db_url" \
  bash scripts/tests/verify-customer-checkout-quote-consent-postgrest.sh; then
  fail 'local Buyer quote-consent PostgREST 403/200 contract failed'
fi

echo 'LOCAL_SCHEMA_RELEASE_READINESS: local Buyer quote-consent PostgREST contract passed.'
echo 'LOCAL_SCHEMA_RELEASE_READINESS: dispatch race evidence cleanup passed.'

set +e
set -o pipefail
supabase db lint --local --level warning 2>&1 | tee "$lint_log"
lint_status=${PIPESTATUS[0]}
set +o pipefail
set -e
[[ "$lint_status" -eq 0 ]] || fail 'database lint failed'

echo 'LOCAL_SCHEMA_RELEASE_READINESS: database lint passed.'

if [[ -x scripts/run-point23-consumer-reconnect-probe.sh ]]; then
  echo 'LOCAL_SCHEMA_RELEASE_READINESS: running Point23 consumer reconnect/replay probes.'
  bash scripts/run-point23-consumer-reconnect-probe.sh
fi

# Rollback integration must run LAST because it deliberately removes the
# candidate RPCs from the disposable local stack, never from production.
if [[ -f supabase/rollback/20261113121000_buyer_delivery_address_and_saved_transporter_authority_v1_down.sql &&
      -f supabase/rollback/20261113121100_delivery_addresses_direct_write_hardening_v1_down.sql ]]; then
  bash -n scripts/tests/verify-buyer-address-rollback-local.sh
  if ! DB_URL="$local_db_url" bash scripts/tests/verify-buyer-address-rollback-local.sh; then
    fail 'Buyer address actual reverse-order rollback proof failed'
  fi
fi
unset local_db_url
echo 'LOCAL_SCHEMA_RELEASE_READINESS: SUCCESS'
