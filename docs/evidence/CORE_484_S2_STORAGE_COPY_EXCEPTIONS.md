# Core #484 — S2 storage copy exceptions (owner-confirmed)

**Issue:** [#484](https://github.com/oasisbaklawa2006/oasis-supabase-core/issues/484)  
**Production project:** `tcxvcatsqqertcnycuop`  
**Recorded:** 2026-12-21 (owner verification via Storage API `/info` + Dashboard folder listing)

## Verified copy — repoint in `20261221200000` (SQL metadata)

| Legacy object (basename) | `product_media.id` | Size (bytes) | ETag | Status |
| --- | --- | ---: | --- | --- |
| `1781471592108-few_baklawa.png` | `2fa974dd-0aa5-4f78-b78a-8fd67626de16` | 1 622 837 | `436d1c9b07f3b3933b838c68e87fa6e0` | Copied and verified (S2) |
| `1794978474619-image.jpg` | `63076479-d385-4c9c-8388-d5ddfbe9b8d2` | 3 313 513 | `799043b402a84b7356057428b15f5c45` | Copied and verified (S2) |

Staging object prefix: `product-media-staging/internal/unassigned/<file>`.

## Orphan — no S2 object; metadata quarantine only

| `product_media.id` | DB-referenced object | Storage evidence |
| --- | --- | --- |
| `13551378-3ac9-4a3d-8f43-95dbc29f8c1d` | `1794976139392-image.jpg` | **404 / NoSuchKey** on object `/info`; absent from listing (`1781471487113-Bourma_Pistachio.png` present in folder). |

**S3:** no copy/repoint for this id until owner approves a replace-from-peer upload.  
**SQL:** `file_url` set to `NULL` (row retained) in `20261221200000_product_media_484_internal_staging_repoint_v1.sql`.

## Gate state

`PR MERGED != STAGE CLEARED`. **S5** public object deletion is explicitly out of scope until post-release verification window.
