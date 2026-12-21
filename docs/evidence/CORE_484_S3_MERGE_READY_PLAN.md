# Core #484 — S3 (S3) + pgTAP V1 merge-ready plan

**Prerequisite evidence:** `CORE_484_S2_STORAGE_COPY_EXCEPTIONS.md` (and optional merge of docs-only PR #741).

**Delivery PR:** single forward migration + pgTAP V1 (this branch). **Do not merge, deploy to production, or run S5 delete** without explicit owner authorization.

## Scope (3-row resolution)

| `product_media.id` | Action |
| --- | --- |
| `2fa974dd-0aa5-4f78-b78a-8fd67626de16` | Repoint `file_url` → authenticated `product-media-staging/internal/unassigned/1781471592108-few_baklawa.png` |
| `63076479-d385-4c9c-8388-d5ddfbe9b8d2` | Repoint → `…/internal/unassigned/1794978474619-image.jpg` |
| `13551378-3ac9-4a3d-8f43-95dbc29f8c1d` | Quarantine: `file_url` → `NULL` (NoSuchKey orphan; no hard delete) |

## Preconditions (owner / human, before production release)

1. S2 copy ETags for the **two** verified objects recorded in the exception log.
2. Read-only inventory still shows exactly these three `internal_only` public-URL rows (re-run SQL from `CORE_484_STORAGE_REMEDIATION_PACKAGE_05c.md` § S0).
3. Protected migration review + human CODEOWNER approval on Core `main`.

## CI / local verification

```bash
supabase db reset
supabase test db supabase/tests/20261221200000_product_media_484_internal_staging_repoint_v1.sql
```

Full `supabase test db` on the PR branch before merge request.

## Explicitly not in this PR

- Production `deploy=true` or manual SQL on `tcxvcatsqqertcnycuop`
- **S5** deletion of public `product-media` originals
- Closing GitHub issue #484 (object-level exposure may persist until S5 + verification)

## Post-merge (human)

1. Protected **Production Migration Release** for `20261221200000` only.
2. V2 unauthenticated GET checks per `CORE_484_STORAGE_REMEDIATION_PACKAGE_05c.md` (note: public URLs may still 200 until S5).
3. Schedule S5 only after hold window and reviewer signed-url spot-check (S4).