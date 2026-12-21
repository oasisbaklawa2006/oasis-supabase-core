# Stage 1 — Core reconciliation (documentation-only preparation)

**Repository:** `oasisbaklawa2006/oasis-supabase-core`  
**Baseline cited for planning:** `523701198de0f0e86586506f57bffcf99e093013` (`5237011`)  
**Current `main` (this branch parent):** `f40ec0fed9639974aad41310c2d7bb440124c774` (`f40ec0f`, merge [#736](https://github.com/oasisbaklawa2006/oasis-supabase-core/pull/736)). Earlier tables below that cite `e261b34` / `25b6889` are retained as dated evidence; the authoritative current state is **05a-runbook** below.  
**Autonomous agents:** do **not** dispatch `deploy=true` production migrations or mutate `tcxvcatsqqertcnycuop` without explicit owner authorization in the current conversation.

This runbook prepares **05a / 05b / 05c** evidence and reviewer gates. It does not authorize deployment.

---

## 05a — Issue #525 and the post-`20261214074500` migration train

### Relationship to [#525](https://github.com/oasisbaklawa2006/oasis-supabase-core/issues/525)

Issue **#525** tracked the **pre-`20261113120000` release-ceiling** collision guard (open PRs touching migrations at or below the release commit ceiling). That collision source work is **cleared** per the issue’s 14 November 2026 update. #525 remains **open** for **cross-system** gates (MSG91 Edge parity, Buyer Auth UAT replacement backend, post-release JWT/revocation UAT) — not for the Indusfood Phase A 19-version bundle.

For deployments **after** Indusfood Phase A, `scripts/check-no-open-migration-prs.sh` only blocks when an **open** PR still carries migration files with timestamps **≤ `RELEASE_MIGRATION_CEILING`** on the exact release SHA. The **16-version train** below is **strictly after** `20261214074500` and is a **separate** protected release once Phase A recovery is accepted.

### Canonical post-ceiling train (Core `main` @ `e261b34`)

*Superseded by the Production ledger readback below:* Production is already at latest `20261218050758`; only the last version in this table is pending. (Original planning text: expected **latest** `20261214074500` before this train is pending.) Pending append-only versions on a full `main` release SHA (newest last):

| Version | Migration file | Primary surface |
|--------|----------------|-----------------|
| `20261215103000` | `catalogue_product_class_approval.sql` | Catalogue class approval |
| `20261215120000` | `wa_recovery_02_order_ambiguity_non_order_skip_and_persona.sql` | WhatsApp recovery |
| `20261215140000` | `3pgs_p1_authority_fixes.sql` | 3PGS authority |
| `20261216150000` | `promote_whatsapp_learning_candidate_to_alias_v1.sql` | Genie/alias promotion |
| `20261216190000` | `core_security_hardening_v1.sql` | Security hardening |
| `20261216210000` | `core_p0_database_hardening_v2.sql` | P0 DB hardening |
| `20261217120000` | `p001_order_pack_conversion.sql` | Order pack conversion |
| `20261217130000` | `buyer_approved_product_aliases_v1.sql` | Buyer aliases |
| `20261217140000` | `product_alias_grant_hardening.sql` | Alias grants |
| `20261217150000` | `product_builder_contract_v1.sql` | Product Builder contract |
| `20261217160000` | `catalogue_approve_product_builder_fields_v1.sql` | Builder approval |
| `20261217170000` | `product_media_audience_no_status_promotion_v1.sql` | Media audience (#484 follow-on) |
| `20261217224500` | `revoke_anon_product_destructive_grants_v1.sql` | Anon product grants |
| `20261218043620` | `product_builder_contributor_reference_access_v1.sql` | Builder contributor reads |
| `20261218050758` | `catalogue_contributor_media_submit_v1.sql` | Contributor media submit |
| `20261219193000` | `p1_users_companies_rls_containment_port.sql` | Users/companies RLS (#732) |

**Count:** 16 versions after `20261214074500`. At commit `e261b34`, `supabase/migrations` holds **574** committed `*.sql` files (verify: `git ls-tree -r --name-only e261b34a25057989a9c7ba80c43c1e69f59388ca -- supabase/migrations | awk '/\.sql$/ { n++ } END { print n+0 }'`). The Indusfood Phase A recovery invariant uses **558** canonical candidates for the 525→544 apply bundle (`INDUSFOOD_2027_PRODUCTION_CUTOVER.md` §A) — not the same figure as the full migration tree on `main`.

### Production ledger readback (supersedes the planning assumption above)

Read-only readback of `supabase_migrations.schema_migrations` on `tcxvcatsqqertcnycuop` after the 2026-12-19 protected apply, verified against Core `main` `25b6889f1fc64b8648f2eab48a2e78f6bbd9f943` (#733; docs-only over `e261b34`, so `supabase/` is identical):

| Fact | Value |
|------|-------|
| Applied rows | **559** (= Phase A 544 + 15) |
| Latest applied version | **`20261218050758`** (`catalogue_contributor_media_submit_v1.sql`) |
| Train versions applied | 15 of 16 (`20261215103000` through `20261218050758`) |
| **Pending append-only** | **only `20261219193000`** (`p1_users_companies_rls_containment_port.sql`, #732) |
| Local files vs ledger | 574 committed files, 559 remote rows; the verifier classifies exactly 1 file (`20261219193000`) as pending, the rest as already reconciled through the remote-history and canonical-lineage ledgers |
| Apply that produced it | `Production Migration Release` run `50466924366`, `workflow_dispatch`, `deploy=true`, SHA `523701198`, 2026-12-19, `Approved production migration deployment` job succeeded |
| `deploy=false` proof for the pending delta | run `50537991209` at `e261b34a2`: Local 574 / Remote 559, latest remote `20261218050758`, pending `20261219193000`, overlay dry-run lists only that file, `check-no-open-migration-prs.sh` OK at `RELEASE_MIGRATION_CEILING=20261219193000`, local replay + pgTAP PASS (Files=391, Tests=7889), lint passed |
| Open PRs touching migrations | none (0 open PRs at readback) |

The earlier statements that ledger max is `20261214074500` and that all 16 versions are pending describe the state **before** run `50466924366` and are retained only as history. Any new release must re-run the `deploy=false` ledger check on its exact SHA; this table is evidence, not authorization. **PR MERGED != STAGE CLEARED.**

### #488 ACL readback (Production, read-only)

`has_function_privilege` on `public.submit_customer_order_v1(text,date)`: `authenticated = false`, `anon = false`, `public = false`, `service_role = true`. The quoted path `submit_customer_order_quoted_v1(text,text,date)` and `customer_checkout_quote_v1()` are authenticated-executable. Behavioural UAT and the caller census against live Buyer/Central clients remain open before #488 is closed.

### 05a-runbook — verified read-only readback 2026-12-21 (CURRENT; supersedes everything below in this section)

Read-only query of `supabase_migrations.schema_migrations` on `tcxvcatsqqertcnycuop` against Core `main` `0dc5e1d9733d01f7a21d34f15aefb422aef8b04c` (`0dc5e1d`, merge of #738):

| Fact | Value |
|------|-------|
| Applied rows | **562** |
| Latest applied version | **`20261220130000`** |
| `20261219193000` (#732) | **APPLIED** |
| `20261220120000` (#735) | **APPLIED** |
| `20261220130000` (#736) | **APPLIED** |
| `20261221080000` (#739, 06a-pre) | **PENDING** |
| `20261221090000` (#738, 06a) | **PENDING** |
| `published_products_v1()` | 19 columns, ending `hero_media_audience`, `usage_scope` (as #735) |
| `customer_documents_v1()` | 11 columns, ending `download_grant_url` (as #736) |
| Apply evidence | `Production Migration Release` runs `50724021061` and `50725176699` (`workflow_dispatch`, SHA `f40ec0f`, dispatched by `oasisbaklawa2006`, both completed/success). The ledger rows are the proof; the run inputs were not re-read here. |

Expected after the two pending versions are applied: **564** rows, latest **`20261221090000`**, pending `none`. Local migration files on `main`: 578. The two pending versions are function-body-only (no signature change). Everything below in this section was written at `f40ec0f` before that apply and is retained only as history; where it says three versions are pending, it is superseded by this table.

Dry-run (read-only; human-dispatched), `release_sha` = current `main`:

```bash
gh api -X POST repos/oasisbaklawa2006/oasis-supabase-core/actions/workflows/production-migration-release.yml/dispatches \
  -f ref=main -f 'inputs[deploy]=false' -f 'inputs[release_sha]=0dc5e1d9733d01f7a21d34f15aefb422aef8b04c'
```

Expected: Local 578 / Remote 562, latest remote `20261220130000`, pending exactly `20261221080000` and `20261221090000`. If `main` moves, repeat on the new SHA. `deploy=true` is never dispatched by an agent. **PR MERGED != STAGE CLEARED.**

#### History (written at `f40ec0f`, superseded)

Basis: Core `main` `f40ec0fed9639974aad41310c2d7bb440124c774`. The Production readback (559 rows, latest `20261218050758`) is unchanged; no apply has happened since run `50466924366`. Since that readback, #735 and #736 merged, so **three** append-only versions on `main` are not yet in Production `tcxvcatsqqertcnycuop`:

| # | Version | File | PR | Surface |
|---|---------|------|----|---------|
| 1 | `20261219193000` | `20261219193000_p1_users_companies_rls_containment_port.sql` | [#732](https://github.com/oasisbaklawa2006/oasis-supabase-core/pull/732) | Users/companies RLS containment |
| 2 | `20261220120000` | `20261220120000_published_products_audience_scope_projection_v1.sql` | [#735](https://github.com/oasisbaklawa2006/oasis-supabase-core/pull/735) | `published_products_v1()` gains `hero_media_audience`, `usage_scope` (DROP + CREATE, grants restored) |
| 3 | `20261220130000` | `20261220130000_customer_documents_download_grant_contract_v1.sql` | [#736](https://github.com/oasisbaklawa2006/oasis-supabase-core/pull/736) | `customer_documents_v1()` gains `download_grant_url`; new `customer_document_artifacts`; storage policy `customer_document_read_owner_v1` |

Local migration files on `main`: 576 (574 at `e261b34` plus #735 and #736 — verify with the `git ls-tree` command above on the release SHA). Expected after an owner-approved apply of all three: **562** remote rows, latest `20261220130000`, pending `none`. #735 and #736 change function return types, so they are **not** signature-neutral (see `STAGE_1_NOTES_09_12_13.md` typegen readiness).

**Expected drift report on `main` before the apply.** The `Production migration and semantic schema parity` job on `main` is red by design while these three versions are pending: its log prints `Pending append-only versions:` followed by exactly the three versions above and exits 1. That is the expected pre-release signal, not a defect. Any pending version other than these three, or any non-append-only drift, is unexpected and must stop the release.

**#488 ACL check outcome (Production, read-only, no change since).** `has_function_privilege` on `public.submit_customer_order_v1(text,date)`: `authenticated = false`, `anon = false`, `public = false`, `service_role = true`. `submit_customer_order_quoted_v1(text,text,date)` and `customer_checkout_quote_v1()` are authenticated-executable (active). The ACL proof part of #488 is satisfied; behavioural UAT and the caller census against live Buyer/Central clients remain open before the issue closes.

**Genie `.xls` MIME parity:** already aligned (Core rejects `application/vnd.ms-excel` in document mode; Buyer rejects `.xls` and routes CSV-labelled files via text mode). No action. See `STAGE_1_NOTES_09_12_13.md`.

**Release dry-run (read-only; human-dispatched).** The workflow is `.github/workflows/production-migration-release.yml` (`Production Migration Release`). `deploy=false` performs the read-only ledger check and overlay dry-run only:

```bash
gh api -X POST repos/oasisbaklawa2006/oasis-supabase-core/actions/workflows/production-migration-release.yml/dispatches \
  -f ref=main \
  -f 'inputs[deploy]=false' \
  -f 'inputs[release_sha]=f40ec0fed9639974aad41310c2d7bb440124c774'
```

If another PR merges first, `main` moves and the run must be repeated on the new exact SHA; the dry-run on `f40ec0f` is only valid evidence for `f40ec0f`. Expected dry-run result: Local 576 / Remote 559, latest remote `20261218050758`, pending exactly the three versions above, overlay dry-run lists only those three files, local replay + pgTAP pass. **`deploy=true` is never dispatched by an agent**; it requires owner approval in the governing conversation and the `supabase-production` environment gate. **PR MERGED != STAGE CLEARED.**

### Staging apply-time check (no separate staging project)

`tcxvcatsqqertcnycuop` is **production-only** (`docs/reconciliation/production-migration-lineage-recovery-2026-08-18.md`). “Staging apply-time” for this train means:

1. **Disposable local replay** on the **exact** release SHA (mandatory before any production write).
2. **Production Migration Release** with `deploy=false` (read-only ledger + overlay dry-run) on that SHA.
3. Optional **Supabase preview branch** replay when Mission Control authorizes hourly cost — never conflate preview with production ledger.

See **§ Apply-time checklist** in `docs/runbooks/INDUSFOOD_2027_PRODUCTION_CUTOVER.md` (Stage 1 appendix added in PR `cursor/stage-1-core-reconciliation-2de1`).

### pgTAP / CI gate (full tree)

From repository root on the release SHA:

```bash
bash scripts/verify-local-schema-release-readiness.sh
```

This runs zero-state `supabase db reset`, semantic manifest compilation, race harnesses, then `supabase test db` (all `supabase/tests/**/*.sql`).

**Train-focused spot checks** (after local replay, `DB_URL` from `supabase status -o env`):

```bash
export DB_URL="$(supabase status -o env | awk -F= '$1=="DB_URL"{sub(/^DB_URL=/,""); print}')"
supabase test db supabase/tests/20261214074500_ensure_product_media_bucket.test.sql
supabase test db supabase/tests/20261217170000_product_media_audience_no_status_promotion_v1.sql
supabase test db supabase/tests/p1_users_companies_rls_containment.sql
supabase test db supabase/tests/product_media_unapproved_metadata_guard.test.sql
supabase test db supabase/tests/20261101040000_customer_checkout_legacy_submit_quote_consent_barrier_v1.sql
```

---

## 05b — PR #732 / `20261219193000` (users & companies RLS containment)

| Item | Status |
|------|--------|
| Orphan concern (merged on GitHub but absent from `5237011`) | **Resolved** — [#732](https://github.com/oasisbaklawa2006/oasis-supabase-core/pull/732) squash-merged **2026-12-19** as `e261b34` |
| Re-land required? | **No** — migration file present on `main` |
| pgTAP contract | `supabase/tests/p1_users_companies_rls_containment.sql` (28 plans; pairs with `20260730_critical_master_table_rls.sql` updates) |
| Production apply | **Not performed** by this preparation — pending protected `Production Migration Release` after Phase A / #525 cross-gates |

**Supersession:** none; this is the authoritative port commit. `20261219193000` is **APPLIED** on Production (readback 2026-12-21, see 05a-runbook).

---

## 05c — Scope: #488 quote consent and #484 anon `product_media`

Detailed scope memos:

- **#488:** `docs/evidence/CORE_488_BUYER_CHECKOUT_QUOTE_CONSENT_CENSUS.md` + closure checklist in `docs/evidence/CORE_488_QUOTE_CONSENT_CLOSURE_SCOPE.md` (this PR).
- **#484:** `docs/evidence/CORE_484_PRODUCT_MEDIA_ANON_EXPOSURE_SCOPE.md` (this PR).

| Issue | Source fix on `main` | Production apply | Issue open because |
|-------|-------------------|------------------|-------------------|
| [#488](https://github.com/oasisbaklawa2006/oasis-supabase-core/issues/488) | `20261101040000_customer_checkout_legacy_submit_quote_consent_barrier_v1.sql` | Unknown until ledger readback on intended release | Behavioral UAT, caller census vs live clients, post-deploy ACL proof, Buyer/Central sequencing |
| [#484](https://github.com/oasisbaklawa2006/oasis-supabase-core/issues/484) | `20261107114000_product_media_unapproved_metadata_guard.sql` + `20261217170000_product_media_audience_no_status_promotion_v1.sql` + `20261217224500_revoke_anon_product_destructive_grants_v1.sql` | Same | Storage URL exposure, anon PostgREST verification, raw bucket remediation |

Neither #488 nor #484 requires a **new** migration for Stage 1 unless production read-only proves the fix versions are **absent** from the ledger (then treat as deployment backlog, not redesign).

---

## Reviewer sign-off blockers (Stage 1)

| Gate | Owner | Blocker |
|------|-------|---------|
| Indusfood Phase A recovery accepted | Mission Control | Signed certificate at ledger **544** / max `20261214074500`; freeze rules satisfied |
| #525 Edge / Auth UAT | Core + Buyer | `msg91-otp` / `msg91-session-bridge` production parity ([#521](https://github.com/oasisbaklawa2006/oasis-supabase-core/issues/521)); Buyer [#64](https://github.com/oasisbaklawa2006/oasis-baklawa/issues/64) replacement preview |
| Post-ceiling train CI | Core reviewer | `verify-local-schema-release-readiness.sh` green on **exact** dispatch SHA |
| Open migration PR collision | Release operator | `check-no-open-migration-prs.sh` clean for release ceiling |
| Production write | `oasisbaklawa2006` + `dineshmutrejabackup-cmd` | `deploy=true` + `supabase-production` approval; **no** agent self-approval |
| #488 closure | Security + Buyer | Post-deploy `has_function_privilege('authenticated', 'submit_customer_order_v1(text,date)', 'EXECUTE') = false`; quoted path UAT |
| #484 closure | Security + AI Studio | Anon cannot SELECT raw `product_media` rows; storage private-bucket plan executed or explicitly waived with evidence |
| Human merge to `main` | CODEOWNER | Core Main Protection ruleset — independent human approval only |

**PR MERGED ≠ STAGE CLEARED.**