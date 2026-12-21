# Stage 1 — release and post-deploy handoff (13-prep)

**Basis:** Core `main` `0dc5e1d9733d01f7a21d34f15aefb422aef8b04c` (verified read-only readback 2026-12-21: Production 562 rows, latest `20261220130000`; `20261219193000`, `20261220120000`, `20261220130000` APPLIED; `20261221080000` and `20261221090000` PENDING). Documentation only. No agent dispatches `deploy=true`; every step marked **HUMAN** needs the owner (and the `supabase-production` environment reviewers) in the governing conversation. **PR MERGED != STAGE CLEARED.**

## A. Pre-apply checklist (all must be true before a human dispatches `deploy=true`)

| # | Gate | Owner | Evidence required | State at `0dc5e1d` |
|---|------|-------|-------------------|--------------------|
| 1 | Studio Product Builder PR #2 merged and its preview verified against Core contract `f001f05` | HUMAN (Studio) | PR merge + preview URL | Studio #337 merged; QA still pending |
| 2 | QA-01 … QA-14 executed and recorded | HUMAN (QA) | Written pass/fail per QA id | **Not recorded** |
| 3 | Staging apply-time measured | HUMAN | Disposable local replay on the exact release SHA: `bash scripts/verify-local-schema-release-readiness.sh` (zero-state `supabase db reset`, semantic manifest, race harnesses, full `supabase test db`), wall-clock recorded. There is no separate staging project; `tcxvcatsqqertcnycuop` is production-only | Replay passes in CI on `main`; duration **not recorded** |
| 4 | `deploy=false` dry-run on the exact release SHA | HUMAN dispatch | Pending list is exactly `20261221080000`, `20261221090000`; Local 578 / Remote 562; overlay dry-run lists only those files; `check-no-open-migration-prs.sh` OK | Not yet run on `0dc5e1d` |
| 5 | `supabase-production` environment reviewers and secrets verified | HUMAN (repo admin) | Required reviewers list in Settings → Environments; secrets present by name only (never print values) | **Not verified by an agent** (no admin read) |
| 6 | Owner decisions closed or explicitly deferred | HUMAN | See § C | Open |
| 7 | No open PRs touching migrations ≤ release ceiling | HUMAN/CI | `scripts/check-no-open-migration-prs.sh` on the release SHA | Must be re-run (cannot run from an agent session: GitHub GraphQL is refused) |
| 8 | Release SHA frozen; if `main` moves, repeat 3–4 on the new SHA | HUMAN | SHA recorded in the approval message | `0dc5e1d` today |

Dry-run command (read-only; human-dispatched):

```bash
gh api -X POST repos/oasisbaklawa2006/oasis-supabase-core/actions/workflows/production-migration-release.yml/dispatches \
  -f ref=main -f 'inputs[deploy]=false' -f 'inputs[release_sha]=0dc5e1d9733d01f7a21d34f15aefb422aef8b04c'
```

`deploy=true` uses the same workflow, the same `release_sha`, and stops at the `supabase-production` approval gate. It is **not** documented here as a runnable command on purpose: the owner supplies it in the approval message.

## B. Post-apply verification (HUMAN, after `deploy=true` succeeds)

- Ledger: 564 rows, latest `20261221090000`, pending `none`; `scripts/verify-production-schema-semantic-drift.sh` clean.
- `published_products_v1()` returns 19 columns ending `hero_media_audience`, `usage_scope`; grants anon/authenticated/service_role, none for PUBLIC.
- `customer_documents_v1()` returns 11 columns ending `download_grant_url`; authenticated-only; `customer_document_artifacts` has no client table grants.
- #488 ACL unchanged: `submit_customer_order_v1(text,date)` not executable by authenticated/anon/public.

## C. Open owner decisions (not Core defaults)

1. `hero_image_url` for `internal_only` media — Task 06a (PR in this series) implements fail-closed withholding; owner confirms.
2. #484: move the 3 `internal_only` objects (package in `docs/evidence/CORE_484_STORAGE_REMEDIATION_PACKAGE_05c.md`) or waive.
3. #736 contract narrowing and the signing path (`docs/evidence/CORE_736_DOWNLOAD_GRANT_SIGNING_SPEC_07a.md`). `download_grant_url` is NULL for every row until a service-role producer writes artifacts.

## D. Post-deploy typegen for Oasis-Baklawa-Central

Run **only after** § B passes, from the Central repository root, with a token able to read project `tcxvcatsqqertcnycuop`:

```bash
supabase gen types typescript --project-id tcxvcatsqqertcnycuop --schema public > src/integrations/supabase/database.types.ts
```

Then a **Central-owned** PR removes the temporary hand-typed RPC boundaries listed in `STAGE_1_NOTES_09_12_13.md`. Core does not edit Central.

## E. Next commands per consumer

- **Buyer/Gifting (Cursor):** after the release, re-read `published_products_v1()` and consume `hero_media_audience` / `usage_scope` only as filters; do **not** treat `hero_image_url` as safe for `internal_only` until 06a is applied. Treat `customer_documents_v1().download_grant_url` as nullable; do not render a download button when NULL. No Buyer edits are made from Core.
- **Central:** § D typegen after deploy.
