#!/usr/bin/env bash
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

check="scripts/check-catalogue-media-promote-production-release.sh"
workflow=".github/workflows/catalogue-media-promote-production-release.yml"
index="supabase/functions/catalogue-media-promote/index.ts"

bash "$check" >/dev/null || { echo "baseline workflow must pass its own check" >&2; exit 1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

expect_fail() {
  local name="$1" file="$2" kind="$3"
  if [[ "$kind" == workflow ]]; then
    RELEASE_WORKFLOW="$file" bash "$check" >/dev/null 2>&1 && { echo "mutation not rejected: $name" >&2; exit 1; }
  else
    FUNCTION_SOURCE="$file" bash "$check" >/dev/null 2>&1 && { echo "mutation not rejected: $name" >&2; exit 1; }
  fi
  return 0
}

mutate_workflow() {
  local name="$1" expr="$2"
  sed -e "$expr" "$workflow" > "$tmp/$name.yml"
  cmp -s "$workflow" "$tmp/$name.yml" && { echo "mutation did not change the workflow: $name" >&2; exit 1; }
  expect_fail "$name" "$tmp/$name.yml" workflow
}

mutate_workflow no-verify-jwt 's|--use-api$|--use-api --no-verify-jwt|'
mutate_workflow other-function 's|supabase functions deploy catalogue-media-promote|supabase functions deploy whatsapp-webhook|'
mutate_workflow wrong-project 's|PROJECT_REF: tcxvcatsqqertcnycuop|PROJECT_REF: skhpmltfjgqitntkmclb|'
mutate_workflow not-main-bound 's|test "\$GITHUB_REF" = refs/heads/main|true|'
mutate_workflow drops-preview-signoff 's|test "\$PREVIEW_APPROVED" = true|true|'
mutate_workflow drops-jwt-assertion 's|\.verify_jwt == true|.status == "ACTIVE"|g'
mutate_workflow unpinned-action 's|actions/checkout@93cb6efe18208431cddfb8368fd83d5badbf9bfd|actions/checkout@v4|'
mutate_workflow auto-trigger 's|^on:$|on:\n  push:|'
mutate_workflow readonly-env-writes 's|environment: supabase-production-readonly|environment: supabase-production|'
mutate_workflow drops-origin-secret-check 's|AI_STUDIO_MEDIA_ALLOWED_ORIGIN|SOMETHING_ELSE|g'
db_write_cmd="supabase db "
db_write_cmd+="push"
mutate_workflow db-write "s|--use-api\$|--use-api\n          $db_write_cmd|"

sed -e 's|asUser.rpc(|admin.rpc(|' "$index" > "$tmp/index-admin-rpc.ts"
expect_fail service-role-approval "$tmp/index-admin-rpc.ts" source
sed -e '0,/admin.rpc(/s||admin.rpc(\n    "some_other_admin_rpc",\n    admin.rpc(|' "$index" > "$tmp/index-extra-admin-rpc.ts"
expect_fail extra-service-role-rpc "$tmp/index-extra-admin-rpc.ts" source
sed -e '0,/admin.rpc(/s||await admin.rpc("some_other_admin_rpc", {});\n  admin.rpc(|' "$index" > "$tmp/index-inline-admin-rpc.ts"
expect_fail inline-service-role-rpc "$tmp/index-inline-admin-rpc.ts" source
sed -e 's|approve_catalogue_media_with_promotion_v1|approve_catalogue_media_submission|g' "$index" > "$tmp/index-plain-approve.ts"
expect_fail unguarded-approval "$tmp/index-plain-approve.ts" source

echo "Catalogue media promote release governance regression verified."
