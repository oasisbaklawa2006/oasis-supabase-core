#!/usr/bin/env bash
set -euo pipefail
umask 077
test "$GITHUB_REPOSITORY" = oasisbaklawa2006/oasis-supabase-core
test "$GITHUB_REF" = refs/heads/main
test "$GITHUB_EVENT_NAME" = workflow_dispatch
test "$QA_PROJECT_REF" = skhpmltfjgqitntkmclb
[[ "$EXPECTED_MAIN_SHA" =~ ^[0-9a-f]{40}$ ]]
check_main() {
  test "$GITHUB_SHA" = "$EXPECTED_MAIN_SHA"
  test "$(git rev-parse HEAD)" = "$EXPECTED_MAIN_SHA"
  test "$(gh api repos/oasisbaklawa2006/oasis-supabase-core/git/ref/heads/main --jq .object.sha)" = "$EXPECTED_MAIN_SHA"
}
check_main
[[ "$CHANGE_REFERENCE" == Core#495/Buyer#74* ]]
case "$RELEASE_MODE" in
  preflight)
    test -z "$RELEASE_AUTHORIZATION$APPROVAL_COMMENT_ID$EXPECTED_SOURCE_SHA256$EXPECTED_INVENTORY_SHA256"
    ;;
  deploy-held)
    test "$RELEASE_AUTHORIZATION" = AUTHORIZE-WA18-QA-HELD-EDGE-DEPLOY
    [[ "$APPROVAL_COMMENT_ID" =~ ^[1-9][0-9]*$ ]]
    [[ "$EXPECTED_SOURCE_SHA256" =~ ^[0-9a-f]{64}$ ]]
    [[ "$EXPECTED_INVENTORY_SHA256" =~ ^[0-9a-f]{64}$ ]]
    ;;
  *) exit 1 ;;
esac
test -n "$SUPABASE_ACCESS_TOKEN"
test -n "$GENIE_QA_CA_CERT_PEM"
private="$(mktemp -d "$RUNNER_TEMP/wa18-held.XXXXXX")"
trap 'rm -rf -- "$private"' EXIT
export PGSSLMODE=verify-full PGCONNECT_TIMEOUT=10
export PGSSLROOTCERT="$private/qa-ca.crt"
export PGOPTIONS='-c default_transaction_read_only=on -c statement_timeout=60000'
printf '%s\n' "$GENIE_QA_CA_CERT_PEM" > "$PGSSLROOTCERT"
openssl x509 -in "$PGSSLROOTCERT" -noout >/dev/null
python3 -I -c 'import runpy,os; runpy.run_path("scripts/genie-qa/verify_qa_target.py")["validate_target"](os.environ["GENIE_QA_DATABASE_URL"])' >/dev/null
find supabase/migrations -maxdepth 1 -type f -name '*.sql' -printf '%f\n' |
  sed -nE 's/^([0-9]{14})_.*\.sql$/\1/p' | LC_ALL=C sort > "$private/source-ledger"
test "$(wc -l < "$private/source-ledger" | tr -d ' ')" = 556
test "$(sort -u "$private/source-ledger" | wc -l | tr -d ' ')" = 556
test "$(tail -n 1 "$private/source-ledger")" = 20261212050100
db_guard() {
  psql "$GENIE_QA_DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 \
    -c 'select version from supabase_migrations.schema_migrations order by version' > "$private/live-ledger" 2>/dev/null
  cmp -s "$private/source-ledger" "$private/live-ledger"
  psql "$GENIE_QA_DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 \
    -f scripts/genie-qa/wa18_held_db_guard.sql > "$private/db-guard" 2>/dev/null
  grep -Fxq t "$private/db-guard"
  test "$(wc -l < "$private/db-guard" | tr -d ' ')" = 1
}
db_guard
python3 -I scripts/genie-qa/stage_wa18_held.py supabase/functions/submit-central-scan "$private/bundle"
python3 -I scripts/edge-function-source-manifest.py "$private/bundle/supabase/functions" submit-central-scan --output "$private/source.json"
source_sha="$(jq -er '.closureSha256|select(test("^[a-f0-9]{64}$"))' "$private/source.json")"
api="https://api.supabase.com/v1/projects/$QA_PROJECT_REF"
get_api() {
  curl --proto '=https' --tlsv1.2 --fail --silent --show-error --max-time 30 \
    -H "Authorization: Bearer $SUPABASE_ACCESS_TOKEN" "$api/$1" > "$2"
}
inventory() {
  get_api functions "$private/functions.json"
  jq -e 'type=="array" and ((map(.slug)|unique|length)==length) and
    all(.[]; (.id|type)=="string" and (.slug|type)=="string" and
    (.version|type)=="number" and (.status|type)=="string" and
    (.verify_jwt|type)=="boolean" and (.ezbr_sha256|type)=="string" and
    (.ezbr_sha256|test("^[a-f0-9]{64}$")))' "$private/functions.json" >/dev/null
  jq -S '[.[]|{id,slug,version,status,verify_jwt,ezbr_sha256}]|sort_by(.slug)' "$private/functions.json" > "$1"
}
secret_guard() {
  get_api secrets "$private/secrets.json"
  jq -e 'type=="array" and ((map(.name)|unique|length)==length) and all(.[]; (.name|type)=="string")' "$private/secrets.json" >/dev/null
  local false_digest
  false_digest="$(printf false | sha256sum | cut -d ' ' -f1)"
  jq -e --arg digest "$false_digest" 'all(.[]; .name!="QA_EASEBUZZ_ENABLED" or .value==$digest)' "$private/secrets.json" >/dev/null
  for name in CENTRAL_SCAN_INGEST_URL CENTRAL_SCAN_READBACK_URL CENTRAL_SCAN_ALLOWED_ORIGIN CENTRAL_SCAN_SHARED_SECRET; do
    if jq -e --arg name "$name" 'any(.[]; .name==$name)' "$private/secrets.json" >/dev/null; then
      printf '%s: present (not certified)\n' "$name"
    else
      printf '%s: absent\n' "$name"
    fi
  done
}
inventory "$private/before.json"
jq -e 'length==7 and all(.[]; .status=="ACTIVE") and
  (map(.slug)|sort)==(["ai-order-parse","buyer-login-gateway","catalogue-ai-copy","catalogue-media-promote","msg91-otp","msg91-session-bridge","payment-provider-create-session"]|sort)' "$private/before.json" >/dev/null
secret_guard
inventory_sha="$(sha256sum "$private/before.json" | cut -d ' ' -f1)"
echo "WA18_QA_HELD_SOURCE_SHA256=$source_sha"
echo "WA18_QA_HELD_INVENTORY_SHA256=$inventory_sha"
echo WA18_QA_HELD_PREFLIGHT_PASS
if [[ "$RELEASE_MODE" == preflight ]]; then exit 0; fi
test "$source_sha" = "$EXPECTED_SOURCE_SHA256"
test "$inventory_sha" = "$EXPECTED_INVENTORY_SHA256"
approval="$(printf 'WA18-QA-HELD-DEPLOY-APPROVED\nmain=%s\nsource=%s\ninventory=%s' "$EXPECTED_MAIN_SHA" "$source_sha" "$inventory_sha")"
validate_approval() {
  jq -e --arg body "$approval" '.user.login=="dineshmutrejabackup-cmd" and
    .issue_url=="https://api.github.com/repos/oasisbaklawa2006/oasis-supabase-core/issues/495" and
    (.created_at|type)=="string" and (.created_at|length)>0 and
    .created_at==.updated_at and
    (.body|gsub("\r";"")|sub("\n+$";""))==$body' >/dev/null
}
gh api "repos/oasisbaklawa2006/oasis-supabase-core/issues/comments/$APPROVAL_COMMENT_ID" | validate_approval
check_main
db_guard
secret_guard
inventory "$private/immediate.json"
cmp -s "$private/before.json" "$private/immediate.json"
supabase --workdir "$private/bundle" functions deploy submit-central-scan \
  --project-ref "$QA_PROJECT_REF" --use-api --yes
mkdir -p "$private/readback"
supabase --workdir "$private/readback" functions download submit-central-scan \
  --project-ref "$QA_PROJECT_REF" --use-api --yes
python3 -I scripts/edge-function-source-manifest.py "$private/readback/supabase/functions" submit-central-scan --output "$private/readback.json"
cmp -s "$private/source.json" "$private/readback.json"
inventory "$private/after.json"
jq -e 'length==8 and any(.[]; .slug=="submit-central-scan" and .status=="ACTIVE" and .verify_jwt==true)' "$private/after.json" >/dev/null
jq -S '[.[]|select(.slug!="submit-central-scan")]' "$private/after.json" > "$private/others.json"
cmp -s "$private/before.json" "$private/others.json"
db_guard
secret_guard
check_main
echo WA18_QA_HELD_DEPLOYMENT_ATTESTED
echo 'WA-18 held QA source and JWT attested; no scan, provider or UAT acceptance authorized.' >> "$GITHUB_STEP_SUMMARY"
