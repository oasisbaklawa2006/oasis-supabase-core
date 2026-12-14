#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cat > "$work/gh" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == api ]]
if [[ "$2" == --paginate ]]; then
  test "$3" = --slurp
  test "$4" = "repos/$GITHUB_REPOSITORY/rules/branches/main?per_page=100"
  printf '[%s]\n' "$MOCK_RULES"
  exit 0
fi
case "$2" in
  */git/ref/heads/main) printf '%s\n' "$MOCK_MAIN_SHA" ;;
  */rules/branches/main) printf '%s\n' "$MOCK_RULES" ;;
  *) exit 9 ;;
esac
MOCK
chmod +x "$work/gh"
export PATH="$work:$PATH"
export GITHUB_REPOSITORY=oasisbaklawa2006/oasis-supabase-core GITHUB_REF=refs/heads/main
export GITHUB_SHA=0123456789abcdef0123456789abcdef01234567
export MOCK_MAIN_SHA="$GITHUB_SHA"
export MOCK_RULES='[{"type":"update","ruleset_id":9},{"type":"update","ruleset_id":2},{"type":"deletion","ruleset_id":4}]'
helper=scripts/check-indusfood-cutover-freeze.sh
bash "$helper" "$GITHUB_SHA" "$work/before.json"
jq -e --arg sha "$GITHUB_SHA" '. == {releaseSha:$sha,updateRulesetIds:[2,9]}' "$work/before.json" >/dev/null
MOCK_RULES='[{"type":"update","ruleset_id":2},{"type":"update","ruleset_id":9}]' bash "$helper" "$GITHUB_SHA" "$work/after.json"
cmp "$work/before.json" "$work/after.json"
MOCK_RULES='[{"type":"update","ruleset_id":3}]' bash "$helper" "$GITHUB_SHA" "$work/changed.json"
if cmp -s "$work/before.json" "$work/changed.json"; then exit 1; fi
reject() {
  if env "$@" bash "$helper" "$GITHUB_SHA" "$work/rejected.json" >/dev/null 2>&1; then
    echo "unsafe freeze evidence accepted: $*" >&2; exit 1
  fi
  test ! -e "$work/rejected.json"
}
reject 'MOCK_RULES=[]'
reject 'MOCK_RULES=[{"type":"deletion","ruleset_id":9}]'
reject 'MOCK_RULES=[{"type":"update","ruleset_id":null}]'
reject 'MOCK_RULES=[{"type":"update","ruleset_id":-1}]'
reject 'MOCK_RULES=[{"type":"update","ruleset_id":2.5}]'
reject 'MOCK_RULES=not-json'
reject 'MOCK_MAIN_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
reject 'GITHUB_REF=refs/heads/other'
reject 'GITHUB_REPOSITORY=other/repo'
echo 'Indusfood freeze evidence fixtures passed (9 rejected cases, stable and changed rule sets).'
