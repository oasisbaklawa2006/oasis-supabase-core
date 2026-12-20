# Stage 1 — Core reconciliation (documentation-only preparation)

**Repository:** `oasisbaklawa2006/oasis-supabase-core`  
**Baseline cited for planning:** `523701198de0f0e86586506f57bffcf99e093013` (`5237011`)  
**Current `main` (this branch parent):** `e261b34a25057989a9c7ba80c43c1e69f59388ca` (`e261b34`, merge [#732](https://github.com/oasisbaklawa2006/oasis-supabase-core/pull/732))  
**Autonomous agents:** do **not** dispatch `deploy=true` production migrations or mutate `tcxvcatsqqertcnycuop` without explicit owner authorization in the current conversation.

This runbook prepares **05a / 05b / 05c** evidence and reviewer gates. It does not authorize deployment.

---

## 05a — Issue #525 and the post-`20261214074500` migration train

### Relationship to [#525](https://github.com/oasisbaklawa2006/oasis-supabase-core/issues/525)

Issue **#525** tracked the **pre-`20261113120000` release-ceiling** collision guard (open PRs touching migrations at or below the release commit ceiling). That collision source work is **cleared** per the issue’s 14 November 2026 update. #525 remains **open** for **cross-system** gates (MSG91 Edge parity, Buyer Auth UAT replacement backend, post-release JWT/revocation UAT) — not for the Indusfood Phase A 19-version bundle.

For deployments **after** Indusfood Phase A, `scripts/check-no-open-migration-prs.sh` only blocks when an **open** PR still carries migration files with timestamps **≤ `RELEASE_MIGRATION_CEILING`** on the exact release SHA. The **16-version train** below is **strictly after** `20261214074500` and is a **separate** protected release once Phase A recovery is accepted.

### Canonical post-ceiling train (Core `main` @ `e261b34`)

Production ledger evidence (when Phase A is accepted) expects **latest** `20261214074500` before this train is pending. Pending append-only versions on a full `main` release SHA (newest last):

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

**Supersession:** none; this is the authoritative port commit. If production ledger max remains `20261214074500`, `20261219193000` is **pending** with the other 15 train versions.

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