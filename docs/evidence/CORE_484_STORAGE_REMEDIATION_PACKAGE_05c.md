# 05c-484 — storage remediation package for `internal_only` product media (#484)

**Status:** **S2 complete** (two verified Storage API copies). **S3 metadata repoint complete** in Core `#742` / `20261221200000_product_media_484_internal_staging_repoint_v1.sql` (merged on `main`). **S5** public object deletion and optional URL `CHECK` remain owner-gated; this doc does not authorize production writes.

## Target state

| Bucket | Contents after remediation |
|--------|---------------------------|
| `product-media` (public) | Approved `consumer_catalogue` assets only |
| `product-images` (public) | Approved `consumer_catalogue` assets only |
| `product-media-staging` (private, existing) | Verified internal bytes for the **two** copied objects under `internal/unassigned/<file>`; orphan row retained with `file_url = NULL` |

Reuse `product-media-staging` (policy `studio_staging_read_owner_or_reviewer_v1`).

## Rows in scope (Production inventory)

| `product_media.id` | Object | S2 copy | S3 SQL |
| --- | --- | --- | --- |
| `2fa974dd-0aa5-4f78-b78a-8fd67626de16` | `1781471592108-few_baklawa.png` | **Done** (ETag verified) | Repointed to authenticated staging URL |
| `63076479-d385-4c9c-8388-d5ddfbe9b8d2` | `1794978474619-image.jpg` | **Done** (ETag verified) | Repointed to authenticated staging URL |
| `13551378-3ac9-4a3d-8f43-95dbc29f8c1d` | `1794976139392-image.jpg` | **Excluded** — NoSuchKey orphan (`CORE_484_S2_STORAGE_COPY_EXCEPTIONS.md`) | `file_url` → `NULL` quarantine only |

**Storage API allowlist (S2):** exactly the **two** basenames above. Do **not** copy or delete `1794976139392-image.jpg` / id `13551378-3ac9-4a3d-8f43-95dbc29f8c1d` until owner approves replace-from-peer.

## Reference format

Authenticated staging URL (validator-private per `catalogue_media_reference_requires_publication_v1()`):

`https://tcxvcatsqqertcnycuop.supabase.co/storage/v1/object/authenticated/product-media-staging/internal/unassigned/<file>`

## Script plan (ordered)

**S0 — Inventory (read-only; re-run on the day).** Expect **three** `internal_only` rows referencing public URLs pre-S3; post-S3 expect **zero** public URLs on non-catalogue rows and **one** null `file_url` orphan.

**S1 — Reader census (read-only).** Completed for Studio reviewer path; no Buyer hero consumption of the two internal assets.

**S2 — Copy (Storage API; HUMAN).** **Complete** for the two allowlisted objects only (see table). Orphan excluded.

**S3 — Repoint migration.** **Complete** (`20261221200000` on `main`). No pattern-match updates; fingerprinted ids.

**S4 — Signed-grant verification.** Reviewer `createSignedUrl` on staging paths; buyers/anon without grant.

**S5 — Remove public originals (HUMAN, hold window).** **Not executed.** Original public objects may still HTTP 200 until deletion.

**S6 — Rollback.** New forward migration restoring prior `file_url` values; never edit migration history.

## Verification

**V1 — pgTAP** (`supabase/tests/20261221200000_product_media_484_internal_staging_repoint_v1.sql`): anon cannot read `internal_only`; no public URLs on non-catalogue rows; approved `consumer_catalogue` rows unchanged.

**V2 — anonymous GET (HUMAN):** Post-S5, original public URLs must not return 200; unauthenticated staging routes fail closed.

## Gates still open

Owner sign-off for **S5** deletion of the **two** verified public originals; optional `NOT VALID` URL guard migration; orphan `13551378` replace path if product still needs that asset.