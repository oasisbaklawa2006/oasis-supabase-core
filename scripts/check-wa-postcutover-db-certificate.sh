#!/usr/bin/env bash
# Issue (one argument) or verify (two arguments) a scoped post-cutover
# prerequisite. Historical Indusfood Phase A certificates are unchanged.
set -Eeuo pipefail
# Report the failed guard's line without tracing commands or credentials.
trap 'printf "WA_POSTCUTOVER_DB_CERTIFICATION_FAILED: line %s (exit %s)\n" "$LINENO" "$?" >&2' ERR
[[ $# -eq 1 || $# -eq 2 ]]
release_sha="$1"
db_sha=4a204461f35db89db6c01582ca356d834d08b55f
db_run=49574732406
# Owner-confirmed Core Main Protection ruleset; historical Phase A is untouched.
freeze_ruleset_id=20838928
db_artifact=16900468776
db_digest=1e101ef95667fba1e1f6af58133eca5ea37382cb22cf5f987f92dc23866adc0a
# Independently successful #711 append-only deployment; preserve both archive pins.
successor_sha=d0a68796009538aec157118053789304eb19e1a2
successor_run=49617277357
successor_artifact=16916972978
successor_digest=1d45d17b35fa53525f7cf7b8de93c9baf3ee4957394ffcc4ee79375879643a36
predicate=https://appverse.dev/attestations/wa-postcutover-db/v1
workflow=.github/workflows/wa-postcutover-db-certification.yml
test "$(git rev-parse HEAD)" = "$release_sha"
git merge-base --is-ancestor "$db_sha" "$release_sha"
git merge-base --is-ancestor "$db_sha" "$successor_sha"
git merge-base --is-ancestor "$successor_sha" "$release_sha"
# Only the reviewed #711 migration and its test may differ from the original DB source.
test "$(git diff --name-status --no-renames "$db_sha" "$successor_sha" -- supabase docs/reconciliation)" = "$(printf 'A\t%s\nA\t%s' supabase/migrations/20261215140000_3pgs_p1_authority_fixes.sql supabase/tests/20261215140000_3pgs_p1_authority_fixes.sql)"
git diff --quiet "$successor_sha" "$release_sha" -- supabase docs/reconciliation
bash scripts/check-indusfood-cutover-freeze.sh "$release_sha" phase-a-freeze.json
if ! jq -e --argjson rule "$freeze_ruleset_id" '.updateRulesetIds | index($rule) != null' phase-a-freeze.json >/dev/null; then
  printf 'WA_POSTCUTOVER_FREEZE_RULE_MISMATCH: expected active update restriction %s; observed IDs: ' "$freeze_ruleset_id" >&2
  jq -c '.updateRulesetIds' phase-a-freeze.json >&2
  exit 1
fi
api="repos/$GITHUB_REPOSITORY/actions"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
validate_certificate() {
  jq -e --arg sha "$release_sha" --arg run "$1" --arg db "$db_sha" --arg digest "$db_digest" --argjson rule "$freeze_ruleset_id" --arg successor "$successor_sha" --arg successor_digest "$successor_digest" \
    '. == {status:"WA_POSTCUTOVER_DB_CERTIFIED",releaseSha:$sha,certificationRunId:$run,projectRef:"tcxvcatsqqertcnycuop",deploymentSha:$db,deploymentRunId:"49574732406",deploymentAttempt:2,deploymentArtifactId:16900468776,deploymentArchiveSha256:$digest,successorDeploymentSha:$successor,successorDeploymentRunId:"49617277357",successorDeploymentAttempt:1,successorDeploymentArtifactId:16916972978,successorDeploymentArchiveSha256:$successor_digest,canonicalCount:561,remoteCount:547,latestVersion:"20261215140000",pending:0,appliedVersions:["20261215103000","20261215120000","20261215140000"],schemaParity:true,contractSmoke:true,productionMutationPerformed:false,freezeRulesetId:$rule}' "$2" >/dev/null
}
if [[ $# -eq 1 ]]; then
  test "$GITHUB_WORKFLOW" = 'WA post-cutover database prerequisite certification'
  test "$GITHUB_RUN_ATTEMPT" = 1
  test -z "${SUPABASE_ACCESS_TOKEN:-}"
  test "$SUPABASE_PROJECT_REF" = tcxvcatsqqertcnycuop
  [[ "$SUPABASE_DB_URL" == *"$SUPABASE_PROJECT_REF"* ]]
  gh api "$api/runs/$db_run" > "$work/deploy-run.json"
  jq -e --arg sha "$db_sha" '.id == 49574732406 and .head_sha == $sha and .head_branch == "main" and .path == ".github/workflows/production-migration-release.yml" and .event == "workflow_dispatch" and .run_attempt == 2 and .status == "completed" and .conclusion == "success"' "$work/deploy-run.json" >/dev/null
  gh api "$api/runs/$db_run/attempts/2/jobs?per_page=100" > "$work/deploy-jobs.json"
  jq -e 'any(.jobs[]; .name == "Production ledger and dry-run verification" and .conclusion == "success") and any(.jobs[]; .id == 152682653080 and .name == "Approved production migration deployment" and .conclusion == "success" and ([.steps[] | select(.conclusion == "success") | .name] as $steps | ["Apply pending migrations from Core main only","Verify production ledger after deployment","Verify production app-governed schema semantic parity","Run production contract smoke tests","Generate migration provenance evidence","Upload deployment evidence"] | all(.[]; . as $name | $steps | index($name) != null)))' "$work/deploy-jobs.json" >/dev/null
  gh api "$api/artifacts/$db_artifact" > "$work/deploy-artifact.json"
  jq -e --arg sha "$db_sha" --arg digest "sha256:$db_digest" '.id == 16900468776 and .workflow_run.id == 49574732406 and .workflow_run.head_sha == $sha and .expired == false and .digest == $digest and .name == ("production-migration-deployment-"+$sha)' "$work/deploy-artifact.json" >/dev/null
  gh api "$api/artifacts/$db_artifact/zip" > "$work/deployment.zip"
  test "$(sha256sum "$work/deployment.zip" | cut -d ' ' -f1)" = "$db_digest"
  gh api "$api/runs/$successor_run" > "$work/successor-run.json"
  jq -e --arg sha "$successor_sha" '.id == 49617277357 and .head_sha == $sha and .head_branch == "main" and .path == ".github/workflows/production-migration-release.yml" and .event == "workflow_dispatch" and .run_attempt == 1 and .status == "completed" and .conclusion == "success"' "$work/successor-run.json" >/dev/null
  gh api "$api/runs/$successor_run/attempts/1/jobs?per_page=100" > "$work/successor-jobs.json"
  jq -e 'any(.jobs[]; .id == 152802606166 and .name == "Production ledger and dry-run verification" and .conclusion == "success") and any(.jobs[]; .id == 152807121799 and .name == "Approved production migration deployment" and .conclusion == "success" and ([.steps[] | select(.conclusion == "success") | .name] as $steps | ["Apply pending migrations from Core main only","Verify production ledger after deployment","Verify production app-governed schema semantic parity","Run production contract smoke tests","Generate migration provenance evidence","Upload deployment evidence"] | all(.[]; . as $name | $steps | index($name) != null)))' "$work/successor-jobs.json" >/dev/null
  gh api "$api/artifacts/$successor_artifact" > "$work/successor-artifact.json"
  jq -e --arg sha "$successor_sha" --arg digest "sha256:$successor_digest" '.id == 16916972978 and .workflow_run.id == 49617277357 and .workflow_run.head_sha == $sha and .expired == false and .digest == $digest and .name == ("production-migration-deployment-"+$sha)' "$work/successor-artifact.json" >/dev/null
  gh api "$api/artifacts/$successor_artifact/zip" > "$work/successor.zip"
  test "$(sha256sum "$work/successor.zip" | cut -d ' ' -f1)" = "$successor_digest"
  python3 scripts/wa-postcutover-db-evidence.py "$work/deployment.zip" "$work/successor.zip" > "$work/expected-remote.txt"
  unset PGOPTIONS
  ro() { PGOPTIONS='-c default_transaction_read_only=on' "$@"; }
  test "$(ro psql "$SUPABASE_DB_URL" -X -A -t -v ON_ERROR_STOP=1 -c 'show transaction_read_only')" = on
  ro bash scripts/verify-production-migration-ledger.sh
  grep -Fxq 'Local migration count: 561' production-migration-ledger-report.txt
  grep -Fxq 'Remote migration count: 547' production-migration-ledger-report.txt
  grep -Fxq 'Latest remote version: 20261215140000' production-migration-ledger-report.txt
  test "$(awk '/^Pending append-only versions:/{flag=1;next} flag{print}' production-migration-ledger-report.txt)" = none
  ro psql "$SUPABASE_DB_URL" -X -A -t -q -v ON_ERROR_STOP=1 -c 'select version from supabase_migrations.schema_migrations order by version' > "$work/current-remote.txt"
  cmp "$work/expected-remote.txt" "$work/current-remote.txt"
  env -u PGOPTIONS bash scripts/verify-production-schema-semantic-drift.sh
  test "$(cat production-schema-semantic-diff.txt)" = none
  ro psql "$SUPABASE_DB_URL" -X -A -t -q -v ON_ERROR_STOP=1 -f scripts/sql/verify-indusfood-phase-a-holds.sql > "$work/holds.json"
  python3 scripts/check-indusfood-phase-a-evidence.py inventory "$work/holds.json" > wa-postcutover-holds-summary.json
  ro psql "$SUPABASE_DB_URL" -X -A -t -q -v ON_ERROR_STOP=1 -c 'select version from supabase_migrations.schema_migrations order by version' > "$work/final-remote.txt"
  cmp "$work/expected-remote.txt" "$work/final-remote.txt"
  jq -n --arg sha "$release_sha" --arg run "$GITHUB_RUN_ID" --arg db "$db_sha" --arg digest "$db_digest" --argjson rule "$freeze_ruleset_id" --arg successor "$successor_sha" --arg successor_digest "$successor_digest" \
    '{status:"WA_POSTCUTOVER_DB_CERTIFIED",releaseSha:$sha,certificationRunId:$run,projectRef:"tcxvcatsqqertcnycuop",deploymentSha:$db,deploymentRunId:"49574732406",deploymentAttempt:2,deploymentArtifactId:16900468776,deploymentArchiveSha256:$digest,successorDeploymentSha:$successor,successorDeploymentRunId:"49617277357",successorDeploymentAttempt:1,successorDeploymentArtifactId:16916972978,successorDeploymentArchiveSha256:$successor_digest,canonicalCount:561,remoteCount:547,latestVersion:"20261215140000",pending:0,appliedVersions:["20261215103000","20261215120000","20261215140000"],schemaParity:true,contractSmoke:true,productionMutationPerformed:false,freezeRulesetId:$rule}' > wa-postcutover-db-certificate.json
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
