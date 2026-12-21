# 05c-484 — storage remediation package for the 3 `internal_only` media objects

**Status:** DRAFT package for owner review. **Nothing here has been executed.** No storage mutation, backfill or migration is authorized by this document; execution needs explicit owner approval and, for the SQL step, the protected `Production Migration Release`. Extends `CORE_484_STORAGE_PRIVATE_BUCKET_PLAN.md` (facts read-only from Production on 2026-12-20; re-run the inventory on the day).

## Target state

| Bucket | Contents after remediation |
|--------|---------------------------|
| `product-media` (public) | Approved `consumer_catalogue` assets only |
| `product-images` (public) | Approved `consumer_catalogue` assets only |
| `product-media-staging` (private, existing) | The 3 `internal_only` objects, under `internal/<product_id\|unassigned>/<file>`; read by owner or catalogue reviewer via policy `studio_staging_read_owner_or_reviewer_v1` |

Recommendation: reuse `product-media-staging` (existing private bucket and policy; no new storage policy). The owner may instead choose a new `product-media-internal` bucket; that adds a migration with its own policy and is not covered here.

## Reference format (finding from Core source)

`catalogue_media_reference_requires_publication_v1()` (`20261121160100`) already classifies references containing `product-media-staging` or `storage/v1/object/(sign|authenticated)/` as **private — held, must not be treated as publishable**. So the repointed `file_url` should be the authenticated route on the staging bucket:

`https://tcxvcatsqqertcnycuop.supabase.co/storage/v1/object/authenticated/product-media-staging/internal/<product_id|unassigned>/<file>`

Consequences, stated plainly:
- This is the format the validator already treats as private; a public-style URL would be wrong.
- Any later attempt to approve or publish these rows through the catalogue RPCs will be held by that predicate. That is the desired fail-closed behaviour for `internal_only`.
- **Unverified:** whether any table trigger rejects a direct `UPDATE` of `file_url` on an already-approved row. The pgTAP replay of the repoint migration is the test; do not assume.

## Script plan (ordered; every step has a stop condition)

**S0 — Inventory (read-only SQL, re-run on the day).**
```sql
select id, product_id, type, status, audience, file_url
from public.product_media
where audience <> 'consumer_catalogue' and file_url like '%/storage/v1/object/public/%';
```
Stop if the result is not exactly the 3 known `internal_only` rows.

**S1 — Reader census (read-only).** Search Buyer, Central, Studio, Gifting and Trace for each object name and product id. Stop if any non-reviewer surface reads them by URL.

**S2 — Copy (Storage API, service role; HUMAN-run, not SQL).** For each row: copy `product-media/<path>` to `product-media-staging/internal/<id>/<file>`, preserving content type. Record size and ETag of source and copy; stop on any mismatch.

**S3 — Repoint migration (separate Core PR, append-only, e.g. `2026MMDDHHMMSS_product_media_internal_private_repoint_v1.sql`).**
```sql
-- ids are the 3 rows from S0; hard-coded, no pattern match
UPDATE public.product_media
SET file_url = '<authenticated staging URL from § Reference format>'
WHERE id IN ('<id1>','<id2>','<id3>') AND audience = 'internal_only';
-- fail closed: abort if not exactly 3 rows changed
DO $$ BEGIN IF (SELECT count(*) FROM public.product_media
  WHERE audience <> 'consumer_catalogue' AND file_url LIKE '%/storage/v1/object/public/%') <> 0
  THEN RAISE EXCEPTION 'internal media still public'; END IF; END $$;
```
Optional second migration after the repoint is applied: `ALTER TABLE public.product_media ADD CONSTRAINT product_media_non_public_audience_private_url CHECK (audience = 'consumer_catalogue' OR file_url NOT LIKE '%/storage/v1/object/public/%') NOT VALID;` then `VALIDATE CONSTRAINT`.

**S4 — Verify in a signed-URL path.** Reviewer reads via `createSignedUrl(path, 300)` on `product-media-staging`; buyers and anon never get a grant.

**S5 — Remove the public originals (HUMAN, after a hold window, suggest 7 days).** Delete the 3 originals from `product-media` only after S2–S4 verify. Staging copy is the system of record.

**S6 — Rollback.** New forward migration restoring the old `file_url`; recopy from staging if originals were deleted. Never edit migration history.

## Verification

**V1 — pgTAP: anon row-read block** (new file `supabase/tests/<version>_product_media_internal_private_repoint_v1.sql`, mirroring `20261217170000_product_media_audience_no_status_promotion_v1.sql`):
```sql
set local role anon;
select is((select count(*) from public.product_media where audience = 'internal_only'), 0::bigint,
  'anon reads no internal_only rows');
reset role;
select is((select count(*) from public.product_media
  where audience <> 'consumer_catalogue' and file_url like '%/storage/v1/object/public/%'), 0::bigint,
  'no non-catalogue media references a public bucket URL');
select is((select count(*) from public.product_media where audience = 'consumer_catalogue' and status = 'approved'
  and file_url not like '%/storage/v1/object/public/%'), 0::bigint,
  'approved consumer_catalogue assets still use public URLs');
```
The last assertion must be checked against the real data distribution before it is committed (the 196 catalogue rows reference public `product-images` URLs per the Production read).

**V2 — unauthenticated direct GET fails on moved objects (HUMAN, read-only):**
```bash
# each original public URL (post S5) — expect non-200 (400/404)
curl -s -o /dev/null -w '%{http_code}\n' "<original public URL>"
# staging authenticated route without a token — expect non-200
curl -s -o /dev/null -w '%{http_code}\n' "<authenticated staging URL>"
# a reviewer-signed URL — expect 200, and non-200 after expiry
```
Note: until S5 runs, the original public URLs still return 200 even after the repoint; the repoint alone does not close the object-level exposure.

## Gates still open

Owner choice (move vs waive; which bucket); reader census result; HUMAN storage copy/delete; the repoint migration PR and its pgTAP replay; protected release for the SQL.
