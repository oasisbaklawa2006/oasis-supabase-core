# Core #484 — S2 storage copy exceptions (owner-confirmed)

**Issue:** [#484](https://github.com/oasisbaklawa2006/oasis-supabase-core/issues/484)  
**Production project:** `tcxvcatsqqertcnycuop`  
**Recorded:** 2026-12-21 (owner verification via Storage API `/info` + Dashboard folder listing)

## Verified copy — eligible for governed repoint when batch policy says go

| Legacy object (basename) | Size (bytes) | ETag | Status |
| --- | ---: | --- | --- |
| `1781471592108-few_baklawa.png` | 1 622 837 | `436d1c9b07f3b3933b838c68e87fa6e0` | Copied and verified |
| `1794978474619-image.jpg` | 3 313 513 | `799043b402a84b7356057428b15f5c45` | Copied and verified |

## HOLD — no S3 / Storage repoint for this row

| `product_media.id` | DB-referenced object | Storage evidence |
| --- | --- | --- |
| `13551378-3ac9-4a3d-8f43-95dbc29f8c1d` | `1794976139392-image.jpg` | **404 / NoSuchKey** on object `/info`; **absent** from folder listing. Same folder contains `1781471487113-Bourma_Pistachio.png` instead. |

**Directive (owner, 2026-12-21):** Hold any **S3 repoint** and any **`file_url` / path repoint** tied to `13551378-3ac9-4a3d-8f43-95dbc29f8c1d` until **DB vs. storage orphan handling** is confirmed (row retirement vs. path correction vs. governed replace-from-peer). Do not invent storage keys or mutate production `product_media` without an approved orphan playbook.

## Gate state

`PR MERGED != STAGE CLEARED`. This evidence log does not close #484.