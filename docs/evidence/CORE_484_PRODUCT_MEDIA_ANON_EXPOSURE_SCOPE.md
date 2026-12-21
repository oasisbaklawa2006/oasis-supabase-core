# Core #484 — Anonymous `product_media` exposure review scope

**Issue:** [#484](https://github.com/oasisbaklawa2006/oasis-supabase-core/issues/484) (OPEN P0)  
**Coordinate with:** AI Studio [#240](https://github.com/oasisbaklawa2006/oasis-ai-studio/issues/240) (if filed).

## Production finding (7 Nov 2026, read-only)

- `anon` had `SELECT` on `public.product_media`.
- Policy **Public read media** used `USING (true)` — enumerated unapproved rows.
- **1 raw** + **194 approved** rows reported.

## Implemented on `main` (layered fixes)

| Version | Migration | Scope |
|---------|-----------|--------|
| `20261107114000` | `product_media_unapproved_metadata_guard.sql` | RLS: anon `USING (status = 'approved')`; revoke TRUNCATE/TRIGGER bypass grants |
| `20261214074500` | `ensure_product_media_bucket.sql` | Bucket contract (Indusfood Phase A tail) |
| `20261217170000` | `product_media_audience_no_status_promotion_v1.sql` | Audience / no promotion without approval |
| `20261217224500` | `revoke_anon_product_destructive_grants_v1.sql` | Broader anon product table hardening |

## pgTAP contracts

| Test file | Covers |
|-----------|--------|
| `supabase/tests/product_media_unapproved_metadata_guard.test.sql` | #484 table grants + RLS (24 tests) |
| `supabase/tests/20261217170000_product_media_audience_no_status_promotion_v1.sql` | Post-train audience rules |
| `supabase/tests/20261214074500_ensure_product_media_bucket.test.sql` | Storage bucket contract |
| `supabase/tests/20260730_critical_master_table_rls.sql` | Master table RLS inventory |

**Run** (local replay): see `docs/runbooks/STAGE_1_CORE_RECONCILIATION.md` §05a.

## Stage 1 scope (this reconciliation)

1. Document that **table metadata** exposure is addressed in committed SQL; **Storage object URLs** may remain public until bucket/policy remediation (called out in `20261107114000` header comment).
2. **No new migration** in Stage 1 unless production read-only shows pre-fix policies or missing versions.
3. Plan **anon PostgREST/SDK** verification on a controlled fixture (approved vs raw row) — out of band to production writes.

## Required work to close #484

| Work item | Notes |
|-----------|--------|
| Read-only production policy/grant inventory | Match `Public read media` qual and `anon` privileges |
| Live anon API request | Prove raw row not returned; approved row still visible where intended |
| Storage bucket privacy / URL rotation | Separate workstream; may require AI Studio + Central media ops. Live S2 copy exceptions: `docs/evidence/CORE_484_S2_STORAGE_COPY_EXCEPTIONS.md` |
| Regression pgTAP in CI | Already in full `supabase test db` |
| Independent security sign-off | Human owner |

## Reviewer sign-off blockers

- Evidence that **metadata enumeration** of raw media is impossible via `anon`.
- Explicit owner decision on **legacy public Storage URLs** (accept risk vs migrate to private bucket + signed URLs).
- Deploy versions through protected release; no Studio-only RLS edits.