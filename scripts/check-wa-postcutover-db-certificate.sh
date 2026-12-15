#!/usr/bin/env bash
# Issue (one argument) or verify (two arguments) a scoped post-cutover
# prerequisite. Historical Indusfood Phase A certificates are unchanged.
set -Eeuo pipefail
# Report the failed guard's line without tracing commands or credentials.
trap 'printf "WA_POSTCUTOVER_DB_CERTIFICATION_FAILED: line %s (exit %s)\n" "$LINENO" "$?" >&2' ERR
[[ $# -eq 1 || $# -eq 2 ]]
release_sha="$1"
# Deployment pins are reviewed source, not operator-supplied inputs.
pins="$(python3 scripts/wa-postcutover-db-evidence.py --pins)"
pin="$(jq -ce '.[-1]' <<< "$pins")"
db_sha="$(jq -er '.sha' <<< "$pin")"
# Owner-confirmed Core Main Protection ruleset; historical Phase A is untouched.
freeze_ruleset_id=20838928
predicate=https://appverse.dev/attestations/wa-postcutover-db/v1
workflow=.github/workflows/wa-postcutover-db-certification.yml
test "$(git rev-parse HEAD)" = "$release_sha"
git merge-base --is-ancestor "$db_sha" "$release_sha"
if ! git diff --quiet "$db_sha" "$release_sha" -- supabase docs/reconciliation; then
  printf 'WA_POSTCUTOVER_DB_BASELINE_STALE: reviewed deployment %s differs from release %s; reconcile evidence before retrying.\n' "$db_sha" "$release_sha" >&2
  git diff --name-only "$db_sha" "$release_sha" -- supabase docs/reconciliation >&2
  exit 1
fi
bash scripts/check-indusfood-cutover-freeze.sh "$release_sha" phase-a-freeze.json
if ! jq -e --argjson rule "$freeze_ruleset_id" '.updateRulesetIds | index($rule) != null' phase-a-freeze.json >/dev/null; then
  printf 'WA_POSTCUTOVER_FREEZE_RULE_MISMATCH: expected active update restriction %s; observed IDs: ' "$freeze_ruleset_id" >&2
  jq -c '.updateRulesetIds' phase-a-freeze.json >&2
  exit 1
fi
api="repos/$GITHUB_REPOSITORY/actions"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
expected_certificate() {
  jq -n --arg sha "$release_sha" --arg run "$1" --argjson pin "$pin" --argjson rule "$freeze_ruleset_id" \
    '{status:"WA_POSTCUTOVER_DB_CERTIFIED",releaseSha:$sha,certificationRunId:$run,projectRef:"tcxvcatsqqertcnycuop",deploymentSha:$pin.sha,deploymentRunId:($pin.run|tostring),deploymentAttempt:$pin.attempt,deploymentArtifactId:$pin.artifact,deploymentArchiveSha256:$pin.digest,canonicalCount:$pin.canonical_count,remoteCount:$pin.remote_count,latestVersion:$pin.latest_version,pending:0,appliedVersions:$pin.versions,schemaParity:true,contractSmoke:true,productionMutationPerformed:false,freezeRulesetId:$rule}'
}
validate_certificate() {
  expected_certificate "$1" > "$work/expected-certificate.json"
  jq -e --slurpfile expected "$work/expected-certificate.json" '. == $expected[0]' "$2" >/dev/null
}
verify_deployment_archive() {
  local entry="$1" archive="$2" run attempt artifact digest sha
  run="$(jq -er '.run' <<< "$entry")"
  attempt="$(jq -er '.attempt' <<< "$entry")"
  artifact="$(jq -er '.artifact' <<< "$entry")"
  digest="$(jq -er '.digest' <<< "$entry")"
  sha="$(jq -er '.sha' <<< "$entry")"
  gh api "$api/runs/$run" > "$work/deploy-run.json"
  jq -e --argjson pin "$entry" '.id == $pin.run and .head_sha == $pin.sha and .head_branch == "main" and .path == ".github/workflows/production-migration-release.yml" and .event == "workflow_dispatch" and .run_attempt == $pin.attempt and .status == "completed" and .conclusion == "success"' "$work/deploy-run.json" >/dev/null
  gh api "$api/runs/$run/attempts/$attempt/jobs?per_page=100" > "$work/deploy-jobs.json"
  jq -e --argjson pin "$entry" 'any(.jobs[]; .name == "Production ledger and dry-run verification" and .conclusion == "success") and any(.jobs[]; .id == $pin.job and .name == "Approved production migration deployment" and .conclusion == "success" and ([.steps[] | select(.conclusion == "success") | .name] as $steps | ["Apply pending migrations from Core main only","Verify production ledger after deployment","Verify production app-governed schema semantic parity","Run production contract smoke tests","Generate migration provenance evidence","Upload deployment evidence"] | all(.[]; . as $name | $steps | index($name) != null)))' "$work/deploy-jobs.json" >/dev/null
  gh api "$api/artifacts/$artifact" > "$work/deploy-artifact.json"
  jq -e --argjson pin "$entry" '.id == $pin.artifact and .workflow_run.id == $pin.run and .workflow_run.head_sha == $pin.sha and .expired == false and .digest == ("sha256:"+$pin.digest) and .name == ("production-migration-deployment-"+$pin.sha)' "$work/deploy-artifact.json" >/dev/null
  gh api "$api/artifacts/$artifact/zip" > "$archive"
  test "$(sha256sum "$archive" | cut -d ' ' -f1)" = "$digest"
  printf 'WA deployment evidence verified: %s (run %s, attempt %s)\n' "$sha" "$run" "$attempt"
}
if [[ $# -eq 1 ]]; then
  test "$GITHUB_WORKFLOW" = 'WA post-cutover database prerequisite certification'
  test "$GITHUB_RUN_ATTEMPT" = 1
  test -z "${SUPABASE_ACCESS_TOKEN:-}"
  test "$SUPABASE_PROJECT_REF" = tcxvcatsqqertcnycuop
  [[ "$SUPABASE_DB_URL" == *"$SUPABASE_PROJECT_REF"* ]]
  jq -ce '.[]' <<< "$pins" > "$work/pins.jsonl"
  archives=()
  previous_sha=''
  while IFS= read -r entry; do
    sha="$(jq -er '.sha' <<< "$entry")"
    git merge-base --is-ancestor "$sha" "$release_sha"
    if [[ -n "$previous_sha" ]]; then
      git merge-base --is-ancestor "$previous_sha" "$sha"
    fi
    archive="$work/deployment-$sha.zip"
    verify_deployment_archive "$entry" "$archive"
    archives+=("$archive")
    previous_sha="$sha"
  done < "$work/pins.jsonl"
  python3 scripts/wa-postcutover-db-evidence.py "${archives[@]}" > "$work/expected-remote.txt"
  unset PGOPTIONS
  ro() { PGOPTIONS='-c default_transaction_read_only=on' "$@"; }
  test "$(ro psql "$SUPABASE_DB_URL" -X -A -t -v ON_ERROR_STOP=1 -c 'show transaction_read_only')" = on
  ro bash scripts/verify-production-migration-ledger.sh
  grep -Fxq "Local migration count: $(jq -er '.canonical_count' <<< "$pin")" production-migration-ledger-report.txt
  grep -Fxq "Remote migration count: $(jq -er '.remote_count' <<< "$pin")" production-migration-ledger-report.txt
  grep -Fxq "Latest remote version: $(jq -er '.latest_version' <<< "$pin")" production-migration-ledger-report.txt
  test "$(awk '/^Pending append-only versions:/{flag=1;next} flag{print}' production-migration-ledger-report.txt)" = none
  ro psql "$SUPABASE_DB_URL" -X -A -t -q -v ON_ERROR_STOP=1 -c 'select version from supabase_migrations.schema_migrations order by version' > "$work/current-remote.txt"
  cmp "$work/expected-remote.txt" "$work/current-remote.txt"
  env -u PGOPTIONS bash scripts/verify-production-schema-semantic-drift.sh
  test "$(cat production-schema-semantic-diff.txt)" = none
  ro psql "$SUPABASE_DB_URL" -X -A -t -q -v ON_ERROR_STOP=1 -f scripts/sql/verify-indusfood-phase-a-holds.sql > "$work/holds.json"
  python3 scripts/check-indusfood-phase-a-evidence.py inventory "$work/holds.json" > wa-postcutover-holds-summary.json
  ro psql "$SUPABASE_DB_URL" -X -A -t -q -v ON_ERROR_STOP=1 -c 'select version from supabase_migrations.schema_migrations order by version' > "$work/final-remote.txt"
  cmp "$work/expected-remote.txt" "$work/final-remote.txt"
  expected_certificate "$GITHUB_RUN_ID" > wa-postcutover-db-certificate.json
  validate_certificate "$GITHUB_RUN_ID" wa-postcutover-db-certificate.json
else
  run="$2"
  [[ "$run" =~ ^[1-9][0-9]*$ ]]
  gh api "$api/runs/$run" > db-prerequisite-run.json
  jq -e --arg sha "$release_sha" --arg path "$workflow" '.name == "WA post-cutover database prerequisite certification" and .path == $path and .head_branch == "main" and .head_sha == $sha and .event == "workflow_dispatch" and .run_attempt == 1 and .status == "completed" and .conclusion == "success"' db-prerequisite-run.json >/dev/null
  gh api "$api/runs/$run/attempts/1/jobs?per_page=100" > "$work/certification-jobs.json"
  jq -e 'any(.jobs[]; .name == "Read-only WA post-cutover database certification" and .conclusion == "success" and ([.steps[] | select(.conclusion == "success") | .name] as $steps | ["Validate pinned migration evidence and current read-only schema","Sign current database prerequisite","Preserve immutable signed evidence"] | all(.[]; . as $name | $steps | index($name) != null)))' "$work/certification-jobs.json" >/dev/null
  gh api --paginate --slurp "$api/runs/$run/artifacts?per_page=100" > db-prerequisite-artifacts.json
  artifact="$(jq -cer --arg n "wa-postcutover-db-$release_sha-1" '[.[].artifacts[] | select(.name == $n and .expired == false)] | if length == 1 then .[0] else error("missing or ambiguous certificate artifact") end' db-prerequisite-artifacts.json)"
  id="$(jq -er '.id' <<< "$artifact")"
  hash="$(jq -er '.digest | sub("^sha256:";"")' <<< "$artifact")"
  [[ "$id" =~ ^[1-9][0-9]*$ && "$hash" =~ ^[0-9a-f]{64}$ ]]
  gh api "$api/artifacts/$id/zip" > "$work/certificate.zip"
  test "$(sha256sum "$work/certificate.zip" | cut -d ' ' -f1)" = "$hash"
  unzip -p "$work/certificate.zip" wa-postcutover-db-certificate.json > "$work/certificate.json"
  validate_certificate "$run" "$work/certificate.json"
  gh attestation verify "$work/certificate.json" --repo "$GITHUB_REPOSITORY" --signer-workflow "$GITHUB_REPOSITORY/$workflow" --predicate-type "$predicate" --format json > "$work/verified.json"
  jq -e --arg uri "https://github.com/$GITHUB_REPOSITORY/actions/runs/$run/attempts/1" --slurpfile cert "$work/certificate.json" 'any(.[]; .verificationResult.signature.certificate.runInvocationURI == $uri and .verificationResult.statement.predicate == $cert[0])' "$work/verified.json" >/dev/null
  cp "$work/certificate.json" wa-postcutover-db-certificate.json
fi
bash scripts/check-indusfood-cutover-freeze.sh "$release_sha" active-main-freeze.json
cmp phase-a-freeze.json active-main-freeze.json
