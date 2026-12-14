#!/usr/bin/env bash
# Read-only, deterministic evidence of the exact main SHA and active update restrictions.
# This records the observed rules, not continuous proof of no administrator bypass.
set -euo pipefail
[[ $# -eq 2 ]] || { echo "usage: $0 <release-sha> <evidence.json>" >&2; exit 2; }
release_sha="$1"
output="$2"
[[ "$release_sha" =~ ^[0-9a-f]{40}$ ]]
test "$GITHUB_REPOSITORY" = oasisbaklawa2006/oasis-supabase-core
test "$GITHUB_REF" = refs/heads/main
test "$GITHUB_SHA" = "$release_sha"
test "$(gh api "repos/$GITHUB_REPOSITORY/git/ref/heads/main" --jq .object.sha)" = "$release_sha"
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
gh api --paginate --slurp "repos/$GITHUB_REPOSITORY/rules/branches/main?per_page=100" | jq -eS --arg sha "$release_sha" '
  [.[][] | select(.type == "update") | .ruleset_id] as $ids
  | if ($ids | length) > 0 and all($ids[]; type == "number" and . > 0 and floor == .)
    then {releaseSha:$sha, updateRulesetIds:($ids | unique | sort)}
    else error("no identifiable active update restriction on main")
    end' > "$tmp"
test "$(gh api "repos/$GITHUB_REPOSITORY/git/ref/heads/main" --jq .object.sha)" = "$release_sha"
mv "$tmp" "$output"
