#!/usr/bin/env bash
# Every named Phase B lane independently verifies the signed recovery at the frozen SHA.
set -euo pipefail
[[ $# -eq 2 ]] || exit 2
release_sha="$1"
run="$2"
[[ "$run" =~ ^[1-9][0-9]*$ ]]
test "$run" != "49304519015"
test "$(git rev-parse HEAD)" = "$release_sha"
bash scripts/check-indusfood-cutover-freeze.sh "$release_sha" phase-a-freeze.json
jq -e '.updateRulesetIds | index(29482455) != null' phase-a-freeze.json >/dev/null
api="repos/$GITHUB_REPOSITORY/actions"
gh api "$api/runs/$run" > db-prerequisite-run.json
jq -e --arg sha "$release_sha" '.name == "Production Migration Release" and .path == ".github/workflows/production-migration-release.yml" and .event == "workflow_dispatch" and .head_branch == "main" and .head_sha == $sha and .run_attempt == 1 and .status == "completed" and .conclusion == "success"' db-prerequisite-run.json >/dev/null
gh api "$api/runs/$run/attempts/1/jobs?per_page=100" > db-prerequisite-jobs.json
jq -e 'any(.jobs[]; .name == "Read-only Phase A recovery certification" and .conclusion == "success") and any(.jobs[]; .name == "Approved production migration deployment" and .conclusion == "skipped")' db-prerequisite-jobs.json >/dev/null
gh api --paginate --slurp "$api/runs/$run/artifacts?per_page=100" > db-prerequisite-artifacts.json
name="indusfood-phase-a-recovery-$release_sha-1"
artifact="$(jq -cer --arg n "$name" '[.[].artifacts[] | select(.name == $n and .expired == false)] | if length == 1 then .[0] else error("missing or ambiguous recovery artifact") end' db-prerequisite-artifacts.json)"
id="$(jq -er '.id' <<< "$artifact")"
hash="$(jq -er '.digest | sub("^sha256:";"")' <<< "$artifact")"
[[ "$id" =~ ^[1-9][0-9]*$ && "$hash" =~ ^[0-9a-f]{64}$ ]]
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
gh api "$api/artifacts/$id/zip" > "$work/certificate.zip"
test "$(sha256sum "$work/certificate.zip" | cut -d ' ' -f1)" = "$hash"
unzip -p "$work/certificate.zip" phase-a-recovery-certificate.json > "$work/certificate.json"
python3 scripts/check-indusfood-phase-a-evidence.py certificate "$work/certificate.json" "$release_sha" "$run"
gh attestation verify "$work/certificate.json" --repo "$GITHUB_REPOSITORY" --signer-workflow "$GITHUB_REPOSITORY/.github/workflows/production-migration-release.yml" --predicate-type https://appverse.dev/attestations/indusfood-phase-a-recovery/v1 --format json > "$work/verified.json"
jq -e --arg uri "https://github.com/$GITHUB_REPOSITORY/actions/runs/$run/attempts/1" --slurpfile cert "$work/certificate.json" 'any(.[]; .verificationResult.signature.certificate.runInvocationURI == $uri and .verificationResult.statement.predicate == $cert[0])' "$work/verified.json" >/dev/null
cp "$work/certificate.json" phase-a-recovery-certificate.json
bash scripts/check-indusfood-cutover-freeze.sh "$release_sha" active-main-freeze.json
cmp phase-a-freeze.json active-main-freeze.json
