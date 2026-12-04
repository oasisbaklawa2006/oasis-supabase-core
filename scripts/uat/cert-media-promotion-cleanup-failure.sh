#!/usr/bin/env bash
# Evidence only: dedicated data-free preview, never production or shared QA.
set -euo pipefail
set +x
umask 077
parent=tcxvcatsqqertcnycuop
release=644212e3ab48f155b55c608dc3e4dc625038b10a
for var in SUPABASE_ACCESS_TOKEN PREVIEW_REF PREVIEW_DB_URL PREVIEW_PUBLISHABLE_KEY PREVIEW_REVIEWER_JWT PREVIEW_ORIGIN PREVIEW_DRAFT_ID PREVIEW_PRODUCT_ID; do
  test -n "$(printenv "$var")" || { echo "Missing $var" >&2; exit 1; }
done
[[ "$PREVIEW_REF" =~ ^[a-z0-9]{20}$ && "$PREVIEW_REF" != "$parent" ]]
for id in "$PREVIEW_DRAFT_ID" "$PREVIEW_PRODUCT_ID"; do [[ "$id" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; done
[[ "$PREVIEW_ORIGIN" =~ ^https://[a-zA-Z0-9.-]+(:[0-9]+)?$ ]]
for cmd in curl jq psql supabase git python3 cmp; do command -v "$cmd" >/dev/null; done
python3 - <<'PY'
import os
from urllib.parse import urlsplit
u=urlsplit(os.environ["PREVIEW_DB_URL"])
ref=os.environ["PREVIEW_REF"]
assert "tcxvcatsqqertcnycuop" not in os.environ["PREVIEW_DB_URL"]
assert (u.hostname == f"db.{ref}.supabase.co" or
        (u.hostname or "").endswith(".pooler.supabase.com") and u.username == f"postgres.{ref}"), "Wrong DB destination"
PY
root="$(git rev-parse --show-toplevel)"
cd "$root"
git diff --quiet "$release" -- supabase/functions/catalogue-media-promote/index.ts supabase/functions/_shared/catalogueMediaPromotion.ts
tmp="$(mktemp -d)"
installed=0
db() { psql "$PREVIEW_DB_URL" -X -qAt -v ON_ERROR_STOP=1 -v draft="$PREVIEW_DRAFT_ID" -v product="$PREVIEW_PRODUCT_ID" "$@"; }
restore() {
  rc=$?
  trap - EXIT
  if [[ "$installed" == 1 ]]; then
    if ! db <<'SQL'
BEGIN;
DROP TRIGGER IF EXISTS cert_media_cleanup_reject_delete ON storage.objects;
DROP TRIGGER IF EXISTS cert_media_cleanup_reject_approval ON public.catalogue_media_submissions;
DROP FUNCTION IF EXISTS cert_media_cleanup_20261204.reject_delete();
DROP FUNCTION IF EXISTS cert_media_cleanup_20261204.reject_approval();
DROP SCHEMA IF EXISTS cert_media_cleanup_20261204;
COMMIT;
SQL
    then echo "FAIL: fault-trigger teardown failed; quarantine this preview." >&2; rc=1; fi
  fi
  rm -rf "$tmp"
  exit "$rc"
}
trap restore EXIT
curl -fsS -H "Authorization: Bearer $SUPABASE_ACCESS_TOKEN" "https://api.supabase.com/v1/projects/$parent/branches" > "$tmp/branches"
jq -e --arg ref "$PREVIEW_REF" --arg parent "$parent" '
  (if type=="array" then . else .branches end) |
  any(.project_ref==$ref and .parent_project_ref==$parent and .name=="cert-media-promotion-cleanup-20261204" and .is_default==false and .with_data==false and .preview_project_status=="ACTIVE_HEALTHY")
' "$tmp/branches" >/dev/null
curl -fsS -H "Authorization: Bearer $SUPABASE_ACCESS_TOKEN" "https://api.supabase.com/v1/projects/$PREVIEW_REF/functions/catalogue-media-promote" > "$tmp/fn"
jq -e '.slug=="catalogue-media-promote" and .status=="ACTIVE" and .verify_jwt==true' "$tmp/fn" >/dev/null
(cd "$tmp" && supabase --workdir "$tmp" functions download catalogue-media-promote --project-ref "$PREVIEW_REF" --use-api >/dev/null)
cmp "$root/supabase/functions/catalogue-media-promote/index.ts" "$tmp/supabase/functions/catalogue-media-promote/index.ts"
cmp "$root/supabase/functions/_shared/catalogueMediaPromotion.ts" "$tmp/supabase/functions/_shared/catalogueMediaPromotion.ts"
url="https://$PREVIEW_REF.supabase.co"
auth=(-H "apikey: $PREVIEW_PUBLISHABLE_KEY" -H "Authorization: Bearer $PREVIEW_REVIEWER_JWT")
reviewer="$(curl -fsS "${auth[@]}" "$url/auth/v1/user" | jq -er .id)"
[[ "$reviewer" =~ ^[0-9a-f-]{36}$ ]]
curl -fsS "${auth[@]}" -H 'Content-Type: application/json' -d '{}' "$url/rest/v1/rpc/is_catalogue_reviewer" | jq -e '.==true' >/dev/null
stage="$(db -v reviewer="$reviewer" <<'SQL'
SELECT s.payload->>'storagePath'
FROM public.catalogue_media_submissions s
JOIN public.products p ON p.id=:'product'::uuid
JOIN storage.objects o ON o.bucket_id='product-media-staging' AND o.name=s.payload->>'storagePath'
WHERE s.id=:'draft'::uuid AND s.submitted_by=:'reviewer'::uuid
  AND o.owner_id=:'reviewer' AND s.status='pending_approval' AND s.operation='create'
  AND s.payload->>'product_id'=:'product' AND p.sku LIKE 'CERT-MEDIA-CLEANUP-%'
  AND NOT (s.payload ? 'file_url' OR s.payload ? 'promotion')
  AND s.payload->>'storagePath' LIKE 'products/'||:'product'||'/submissions/%'
  AND NOT EXISTS (SELECT 1 FROM public.catalogue_media_promotion_claims_v1 c WHERE c.draft_id=s.id);
SQL
)"
[[ "$stage" =~ ^products/[0-9a-f-]{36}/submissions/[a-zA-Z0-9._-]+\.png$ ]]
curl -fsS "${auth[@]}" "$url/storage/v1/object/authenticated/product-media-staging/$stage" -o "$tmp/source.png"
test -s "$tmp/source.png"
code="$(curl -sS -o /dev/null -D "$tmp/cors" -w '%{http_code}' -X OPTIONS -H "Origin: $PREVIEW_ORIGIN" -H 'Access-Control-Request-Method: POST' "$url/functions/v1/catalogue-media-promote")"
[[ "$code" == 204 ]]
grep -iFx "access-control-allow-origin: $PREVIEW_ORIGIN" <(tr -d '\r' < "$tmp/cors") >/dev/null
db -v prefix="products/$PREVIEW_PRODUCT_ID/promoted/$PREVIEW_DRAFT_ID" <<'SQL'
BEGIN;
CREATE SCHEMA cert_media_cleanup_20261204;
CREATE FUNCTION cert_media_cleanup_20261204.reject_approval() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog AS $fn$
BEGIN
  IF NEW.id::text=TG_ARGV[0] AND NEW.payload ? 'promotion' THEN
    RAISE EXCEPTION 'CERT_MEDIA_APPROVAL_FAILURE';
  END IF;
  RETURN NEW;
END
$fn$;
CREATE FUNCTION cert_media_cleanup_20261204.reject_delete() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog AS $fn$
BEGIN
  IF OLD.bucket_id='product-media' AND left(OLD.name,length(TG_ARGV[0])+1)=TG_ARGV[0]||'/' THEN
    RAISE EXCEPTION 'CERT_MEDIA_STORAGE_REMOVAL_FAILURE';
  END IF;
  RETURN OLD;
END
$fn$;
CREATE TRIGGER cert_media_cleanup_reject_approval BEFORE UPDATE OF payload ON public.catalogue_media_submissions
FOR EACH ROW EXECUTE FUNCTION cert_media_cleanup_20261204.reject_approval(:'draft');
CREATE TRIGGER cert_media_cleanup_reject_delete BEFORE DELETE ON storage.objects
FOR EACH ROW EXECUTE FUNCTION cert_media_cleanup_20261204.reject_delete(:'prefix');
COMMIT;
SQL
installed=1
payload="$(jq -nc --arg id "$PREVIEW_DRAFT_ID" '{draft_id:$id}')"
invoke() { curl -sS -o "$tmp/response" -w '%{http_code}' "${auth[@]}" -H "Origin: $PREVIEW_ORIGIN" -H 'Content-Type: application/json' --data "$payload" "$url/functions/v1/catalogue-media-promote"; }
code="$(invoke)"
[[ "$code" == 500 ]]
jq -e '.error=="approval_failed_cleanup_pending" and (.detail|contains("CERT_MEDIA_APPROVAL_FAILURE"))' "$tmp/response" >/dev/null
promoted="$(jq -er .promoted_path "$tmp/response")"
[[ "$promoted" == "products/$PREVIEW_PRODUCT_ID/promoted/$PREVIEW_DRAFT_ID/"* ]]
state="$(db -v promoted="$promoted" <<'SQL'
SELECT count(*) FROM public.catalogue_media_promotion_claims_v1 c
JOIN public.catalogue_media_submissions s ON s.id=c.draft_id
JOIN storage.objects o ON o.bucket_id='product-media' AND o.name=c.promoted_path
WHERE c.draft_id=:'draft'::uuid AND c.status='cleanup' AND c.copy_started AND c.copy_confirmed
  AND c.promoted_path=:'promoted' AND s.status='pending_approval' AND NOT (s.payload ? 'promotion');
SQL
)"
[[ "$state" == 1 ]]
curl -fsS "$url/storage/v1/object/public/product-media/$promoted" -o "$tmp/retained.png"
cmp "$tmp/source.png" "$tmp/retained.png"
code="$(invoke)"
[[ "$code" == 409 ]]
jq -e '.error=="promotion_in_progress" or .error=="cleanup_pending_operator_review"' "$tmp/response" >/dev/null
db <<'SQL'
UPDATE public.catalogue_media_promotion_claims_v1 SET lease_expires_at=now()-interval '1 second'
WHERE draft_id=:'draft'::uuid AND status='cleanup';
SQL
code="$(invoke)"
[[ "$code" == 409 ]]
jq -e '.error=="cleanup_pending_operator_review"' "$tmp/response" >/dev/null
echo "PASS: exact deployed source; actual Edge approval rollback; actual failed Storage cleanup; retained bytes; durable cleanup claim; retry and expiry fencing."
echo "Fixture retained for operator verification; fault triggers removed on exit. Recover by real Storage API deletion + trusted cleanup_done, then discard the dedicated preview."
