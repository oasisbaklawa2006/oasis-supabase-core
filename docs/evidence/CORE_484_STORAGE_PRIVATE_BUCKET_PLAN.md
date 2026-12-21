# #484 — private-bucket plan for `internal_only` product media (checklist; not executed)

**Status:** DRAFT checklist for owner review. Nothing here has been run. No migration, storage mutation or deploy is authorized by this document.
**Facts below were read-only from Production `tcxvcatsqqertcnycuop` on 2026-12-20 (Core `main` `25b6889`).**

## What is already closed (row level)

- `public.product_media` anon policy `Public read media`: `status = 'approved' AND audience = 'consumer_catalogue'`. Anon table grant: `SELECT` only.
- Authenticated read: approved rows with audience `consumer_catalogue` or `b2b_portal`, plus writers and catalogue reviewers.
- Rows: **196 `consumer_catalogue`**, **3 `internal_only`**.

## What is still open (object level)

| Item | Fact |
|------|------|
| `product-media` bucket | `public = true`, 50 MiB, 8 MIME types |
| `product-images` bucket | `public = true`, 10 MiB, image MIME types |
| Storage policies | `Public read product media buckets`, `Public read product-media`, `Public read product-images` (role `public`) |
| The 3 `internal_only` rows | `file_url` points at `…/storage/v1/object/public/product-media/products/<unassigned or product id>/raw/<file>` — anyone holding the URL can fetch the object even though the row is hidden |
| Private staging bucket | `product-media-staging` exists (`public = false`, 50 MiB, same MIME list); read policy `studio_staging_read_owner_or_reviewer_v1` (owner or catalogue reviewer) |

The 196 public-catalogue rows reference public `product-images` URLs and **must keep working**. This plan therefore moves **only the non-public rows' objects**, never the buckets themselves.

## Decision needed from the owner before any step

1. Move the 3 internal objects to a private bucket (this plan), **or** explicitly waive with evidence that the three URLs are unguessable and unused.
2. Which private bucket: reuse `product-media-staging` (existing owner/reviewer policy), or create `product-media-internal` (new migration with its own policy).

## Checklist (if option 1 is chosen)

### 0. Preconditions
- [ ] Core release containing `20261217170000_product_media_audience_no_status_promotion_v1.sql` is applied (it is, ledger max `20261218050758`).
- [ ] Confirm no consumer reads these 3 rows by URL: search Buyer/Central/Studio for the three object names; confirm Studio's media workspace reads them through the reviewer path.
- [ ] Read-only inventory (re-run on the day):
  ```sql
  select id, product_id, type, status, audience, file_url
  from public.product_media
  where audience <> 'consumer_catalogue' and file_url like '%/storage/v1/object/public/%';
  ```
  Expect exactly the 3 `internal_only` rows. Any other audience means stop and reassess.

### 1. Copy (storage API, service role; not SQL)
- [ ] For each row, copy the object from `product-media/<path>` to `product-media-staging/internal/<product_id|unassigned>/<file>` using the Storage API (`copy`), preserving content type.
- [ ] Verify byte size and ETag equality of source and copy. Record both in the evidence log.

### 2. Repoint (one reviewed forward migration, separate PR)
- [ ] `UPDATE public.product_media SET file_url = <new reference> WHERE id IN (<the 3 ids>)`. The reference format must pass `catalogue_media_reference_validation_v2` and the media-hold triggers (`20261121160100`–`20261121160500`); **verify against those functions before choosing a format** (storage:// style vs a path). If they reject non-public references, the migration must extend the validator first.
- [ ] pgTAP: the 3 rows no longer match `%/object/public/%`; audience unchanged; anon `select` still returns 0 of them.
- [ ] Optional guard (propose separately): `CHECK (audience = 'consumer_catalogue' OR file_url NOT LIKE '%/storage/v1/object/public/%') NOT VALID`, then `VALIDATE` after the repoint.

### 3. Signed-grant path (no new DB function needed)
- [ ] Reviewers/staff read the private object with `supabase.storage.from('product-media-staging').createSignedUrl(path, 300)`; this works only where `studio_staging_read_owner_or_reviewer_v1` (or the new bucket's policy) allows the caller.
- [ ] Buyers and anon never receive a grant for `internal_only` objects.
- [ ] Studio shows internal media through the signed URL; confirm in the Studio media workspace.

### 4. Remove the public originals
- [ ] Only after steps 1–3 verify: delete the three originals from `product-media`. Keep the staging copy as the system of record. Hold deletion for a defined window (suggest 7 days) with the copy ETags logged.

### 5. Anonymous GET verification (read-only)
- [ ] `curl -sI "<each original public URL>"` must return a non-200 (expected 400/404) after deletion.
- [ ] `curl -sI "<unauthenticated staging path>"` must return non-200.
- [ ] A reviewer-signed URL returns 200 and stops returning 200 after expiry.
- [ ] pgTAP/psql: `set local role anon; select count(*) from public.product_media where audience = 'internal_only'` returns 0.

### 6. Rollback
- [ ] Reverse the repoint migration with a new forward migration restoring the old `file_url`; recopy the object back if the original was deleted (the staging copy is the source). Never rewrite migration history.

## Out of scope / not decided here
- Making `product-images` / `product-media` private (would break the 196 public-catalogue rows and Buyer/Gifting hero images).
- Retention policy for deleted originals.
- Any production write. Execution needs explicit owner authorization in the current conversation and the protected release workflow for the migration.
