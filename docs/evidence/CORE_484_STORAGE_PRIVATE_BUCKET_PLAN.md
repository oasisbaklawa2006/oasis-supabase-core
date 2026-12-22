# #484 — private-bucket plan for `internal_only` product media (checklist)

**Status:** **S2 complete** (two-object Storage API allowlist). **S3 repoint merged** on Core `main` (`20261221200000`). **S5** public deletion still open. No further storage mutation authorized here.

**Facts:** Production read `tcxvcatsqqertcnycuop` 2026-12-20; S2 evidence 2026-12-21 (`CORE_484_S2_STORAGE_COPY_EXCEPTIONS.md`).

## What is already closed (row level)

- `public.product_media` anon policy: approved `consumer_catalogue` only.
- Authenticated read: `consumer_catalogue`, `b2b_portal`, writers, catalogue reviewers.
- Rows: **196 `consumer_catalogue`**, **3 `internal_only`** (one orphan quarantined with `file_url = NULL` post-S3).

## What is still open (object level)

| Item | Fact |
|------|------|
| `product-media` / `product-images` buckets | Remain public for the 196 catalogue assets |
| Two verified internal objects | Bytes on **`product-media-staging`**; DB repointed off public URLs (**S3 done**) |
| Orphan `13551378…` / `1794976139392-image.jpg` | **Not** on S2 allowlist; metadata quarantined only |
| Public originals (two copied files) | Still in `product-media` until **S5** owner deletion window |

The 196 catalogue rows keep public `product-images` URLs.

## Decision (recorded)

Owner chose **move metadata + staging bytes** for the two verified objects; orphan held until replace approved.

Private bucket: **`product-media-staging`** (existing reviewer/owner read policy).

## Checklist

### 0. Preconditions
- [x] Core release through `20261221200000` applied on `main`.
- [x] Reader census: no Buyer consumption of the two internal assets by URL.
- [x] Inventory: three `internal_only` rows documented; two repointed + one orphan.

### 1. Copy (storage API, service role; not SQL)
- [x] Copy **only** `1781471592108-few_baklawa.png` and `1794978474619-image.jpg` to `product-media-staging/internal/unassigned/<file>` (ETags logged in S2 doc).
- [x] **Exclude** `1794976139392-image.jpg` (`13551378-3ac9-4a3d-8f43-95dbc29f8c1d`) — NoSuchKey.

### 2. Repoint (Core PR — merged)
- [x] `20261221200000_product_media_484_internal_staging_repoint_v1.sql` + pgTAP V1.
- [ ] Optional `CHECK` guard — separate proposal if still desired.

### 3. Signed-grant path
- [ ] Reviewer signed URL smoke in Studio (post-release).

### 4. Remove the public originals
- [ ] **S5 not done** — delete **two** verified public originals only after hold window (never the orphan path).

### 5. Anonymous GET verification
- [ ] Post-S5 curls: public URLs non-200; staging unauthenticated non-200.

### 6. Rollback
- [ ] Forward-only migration to restore URLs if ever needed.

## Out of scope

Making public buckets private wholesale; retention policy; production writes without protected release.