#!/usr/bin/env bash
# Only queries the deployed schema and immutable Actions evidence. No Production management token.
set -euo pipefail
: "${SUPABASE_DB_URL:?read-only environment DB URL required}"
test "$SUPABASE_PROJECT_REF" = tcxvcatsqqertcnycuop
[[ "$SUPABASE_DB_URL" == *"$SUPABASE_PROJECT_REF"* ]]
test -z "${SUPABASE_ACCESS_TOKEN:-}"
test "$GITHUB_RUN_ATTEMPT" = 1
test "$GITHUB_SHA" = "$RELEASE_SHA"
test "$(git rev-parse HEAD)" = "$RELEASE_SHA"
# Only a short, linear chain of separately approved governance corrections may bridge the
# original release: the original SHA must be an ancestor, no merge commits, at most eight commits.
git merge-base --is-ancestor 012e708d92a37bf037b623cbff2b83f5765df369 HEAD
test -z "$(git rev-list --merges 012e708d92a37bf037b623cbff2b83f5765df369..HEAD)"
test "$(git rev-list --count 012e708d92a37bf037b623cbff2b83f5765df369..HEAD)" -le 8
git diff --quiet 012e708d92a37bf037b623cbff2b83f5765df369 HEAD -- supabase
while IFS= read -r path; do
  case "$path" in
    .github/workflows/production-migration-release.yml|.github/workflows/submit-central-scan-production-release.yml|.github/workflows/whatsapp-content-interpret-production-release.yml|.github/workflows/whatsapp-packet-ai-worker-production-release.yml|.github/workflows/catalogue-media-promote-production-release.yml|.github/workflows/catalogue-ai-copy-production-release.yml|.github/workflows/buyer-genie-ai-order-parse-production-release.yml|.github/workflows/whatsapp-packet-ai-consumer-production-release.yml|scripts/check-indusfood-*|scripts/certify-indusfood-phase-a-readonly.sh|scripts/check-catalogue-media-promote-production-release.sh|scripts/check-ai-order-parse-production-release.rb|scripts/check-catalogue-ai-copy-production-release.rb|scripts/check-production-write-authority.sh|scripts/sql/verify-indusfood-phase-a-holds.sql|scripts/tests/verify-indusfood-cutover-freeze.sh|scripts/tests/verify-ai-order-parse-production-release.rb|scripts/tests/verify-catalogue-ai-copy-production-release.rb|scripts/tests/test-indusfood-phase-a-evidence.py|docs/runbooks/INDUSFOOD_2027_PRODUCTION_CUTOVER.md) ;;
    *) echo "Unexpected recovery bridge path: $path" >&2; exit 1 ;;
  esac
done < <(git diff --name-only 012e708d92a37bf037b623cbff2b83f5765df369 HEAD)
test "$(find supabase/migrations -maxdepth 1 -type f -name '*.sql' | wc -l)" -eq 558
bash scripts/check-indusfood-cutover-freeze.sh "$RELEASE_SHA" recovery-freeze-before.json
jq -e '.updateRulesetIds | index(29482455) != null' recovery-freeze-before.json >/dev/null
api="repos/$GITHUB_REPOSITORY/actions"
gh api "$api/runs/49304519015" > original-run.json
jq -e '.id == 49304519015 and .head_sha == "012e708d92a37bf037b623cbff2b83f5765df369" and .head_branch == "main" and .path == ".github/workflows/production-migration-release.yml" and .event == "workflow_dispatch" and .run_attempt == 1 and .status == "completed" and .conclusion == "failure"' original-run.json >/dev/null
gh api "$api/runs/49304519015/attempts/1/jobs?per_page=100" > original-jobs.json
jq -e 'any(.jobs[]; .name == "Production ledger and dry-run verification" and .conclusion == "success") and any(.jobs[]; .id == 151710108468 and .name == "Approved production migration deployment" and .conclusion == "failure" and any(.steps[]; .name == "Apply pending migrations from Core main only" and .conclusion == "success") and any(.steps[]; .name == "Verify production ledger after deployment" and .conclusion == "failure") and any(.steps[]; .name == "Generate migration provenance evidence" and .conclusion == "success") and any(.steps[]; .name == "Upload deployment evidence" and .conclusion == "success"))' original-jobs.json >/dev/null
gh api "$api/artifacts/16762981286" > original-artifact.json
jq -e '.id == 16762981286 and .workflow_run.id == 49304519015 and .workflow_run.head_sha == "012e708d92a37bf037b623cbff2b83f5765df369" and .expired == false and .digest == "sha256:a13a594db470e199119a63266572a76ee79efdbb2495a1eb1884349b1039ceb5" and .name == "production-migration-deployment-012e708d92a37bf037b623cbff2b83f5765df369"' original-artifact.json >/dev/null
gh api "$api/artifacts/16762981286/zip" > original.zip
python3 scripts/check-indusfood-phase-a-evidence.py original original.zip original-evidence > expected-remote.txt
# Every production connection defaults to read-only; queries are explicit
# read-only transactions. Local schema replay uses a disposable local stack.
# PGOPTIONS is applied per command, never exported: the schema census also starts and replays a
# disposable LOCAL Supabase stack, whose CREATE SCHEMA statements a session-wide read-only default
# would reject (SQLSTATE 25006). Every command that reaches Production runs through ro(); the
# census (Production manifest SQL is itself BEGIN READ ONLY) runs with PGOPTIONS removed.
unset PGOPTIONS
ro() { PGOPTIONS='-c default_transaction_read_only=on' "$@"; }
test "$(ro psql "$SUPABASE_DB_URL" -X -A -t -v ON_ERROR_STOP=1 -c 'show transaction_read_only')" = on
ro bash scripts/verify-production-migration-ledger.sh
grep -Fxq 'Local migration count: 558' production-migration-ledger-report.txt
grep -Fxq 'Remote migration count: 544' production-migration-ledger-report.txt
grep -Fxq 'Latest remote version: 20261214074500' production-migration-ledger-report.txt
test "$(awk '/^Pending append-only versions:/{flag=1;next} flag{print}' production-migration-ledger-report.txt)" = none
ro psql "$SUPABASE_DB_URL" -X -A -t -q -v ON_ERROR_STOP=1 -c 'select version from supabase_migrations.schema_migrations order by version' > current-remote.txt
cmp expected-remote.txt current-remote.txt
env -u PGOPTIONS bash scripts/verify-production-schema-semantic-drift.sh
test "$(cat production-schema-semantic-diff.txt)" = none
# The production observer may be the restricted catalog-only role, which cannot SELECT the app rollout
# tables or storage.* (or can SELECT them but is filtered by row level security). Probe that by oid
# (no name resolution, so a missing schema USAGE cannot error);
# catalog checks always run, row-level checks run only where readable and are otherwise reported as
# restricted_observer_catalog_only in the certificate rather than failing or silently passing.
probe="$(ro psql "$SUPABASE_DB_URL" -X -A -t -q -v ON_ERROR_STOP=1 -c "
with me as (select rolsuper or rolbypassrls as sees_all_rows from pg_roles where rolname = current_user),
readable as (
  select n.nspname, c.relname,
    has_schema_privilege(current_user, n.oid, 'USAGE') and has_table_privilege(current_user, c.oid, 'SELECT')
      and ((select sees_all_rows from me) or not c.relrowsecurity) as ok
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where (n.nspname = 'public' and c.relname in ('finance_commercial_policy_rollout','finance_credit_exposure_rollout'))
     or (n.nspname = 'storage' and c.relname in ('buckets','objects')))
select
  coalesce((select count(*) = 2 and bool_and(ok) from readable where nspname = 'public'), false),
  coalesce((select ok from readable where nspname = 'storage' and relname = 'buckets'), false),
  coalesce((select ok from readable where nspname = 'storage' and relname = 'objects'), false)")"
IFS='|' read -r can_flags can_bucket can_objects <<< "$probe"
for v in "$can_flags" "$can_bucket" "$can_objects"; do [[ "$v" == t || "$v" == f ]]; done
tf() { [[ "$1" == t ]] && echo true || echo false; }
ro psql "$SUPABASE_DB_URL" -X -A -t -q -v ON_ERROR_STOP=1 -v flags="$(tf "$can_flags")" -v bucket="$(tf "$can_bucket")" -v objects="$(tf "$can_objects")" -f scripts/sql/verify-indusfood-phase-a-holds.sql > current-product-media.json
# No pre-apply inventory exists. Where storage.objects is readable the SQL asserts exactly 56 objects older
# than the original run and none modified since (later additions allowed) and the full inventory SHA-256 is
# recorded; otherwise the row-level checks are reported as restricted_observer_catalog_only.
inventory_json="$(python3 scripts/check-indusfood-phase-a-evidence.py inventory current-product-media.json)"
# Reconfirm ledger and freeze after the last query.
ro psql "$SUPABASE_DB_URL" -X -A -t -q -v ON_ERROR_STOP=1 -c 'select version from supabase_migrations.schema_migrations order by version' > final-remote.txt
cmp expected-remote.txt final-remote.txt
bash scripts/check-indusfood-cutover-freeze.sh "$RELEASE_SHA" recovery-freeze-after.json
cmp recovery-freeze-before.json recovery-freeze-after.json
jq -n --arg sha "$RELEASE_SHA" --arg run "$GITHUB_RUN_ID" --argjson inv "$inventory_json" --slurpfile provenance original-evidence/production-migration-provenance.json '{
  status:"PHASE_A_RECOVERY_CERTIFIED", releaseSha:$sha, recoveryRunId:$run,
  originalRunId:"49304519015",originalSha:"012e708d92a37bf037b623cbff2b83f5765df369",originalArtifactId:16762981286,
  originalArchiveSha256:"a13a594db470e199119a63266572a76ee79efdbb2495a1eb1884349b1039ceb5",projectRef:"tcxvcatsqqertcnycuop",freezeRulesetId:29482455,
  counts:{canonical:558,beforeRemote:525,afterRemote:544,applied:19},latestVersion:"20261214074500",
  pending:0,appliedVersions:[$provenance[0].applied_versions[].version],
  productionMutationPerformed:false,schemaParity:true,contractSmoke:true,heldMutators:18,publicationHeld:true,
  verificationMode:$inv.mode, rowLevelChecks:$inv.checks,
  preservedObjects:(if $inv.objectCount == null then null else 56 end), objectCount:$inv.objectCount,
  postRunAdditions:(if $inv.objectCount == null then null else ($inv.objectCount - 56) end), inventorySha256:$inv.sha256,
  publicationPosture:"authenticated_only"
}' > phase-a-recovery-certificate.json
python3 scripts/check-indusfood-phase-a-evidence.py certificate phase-a-recovery-certificate.json "$RELEASE_SHA" "$GITHUB_RUN_ID"
