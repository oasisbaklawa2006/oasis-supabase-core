# Indusfood 2027 — governed Production cutover

Target: `tcxvcatsqqertcnycuop`. Source-only preparation is not deployment authority. No merge, dispatch, secret change or activation is authorized by this document.

## 0. Freeze and prepare

1. Certify and merge the reviewed release workflow PR through CODEOWNER, then record the final full Core main SHA and its green checks. Freeze that exact SHA BEFORE Phase A: an authorized administrator activates a main update-restriction ruleset, verifies it applies to main and independently records ruleset ID, SHA, freeze start and the no-bypass agreement. Keep the restriction active through ALL seven releases and final acceptance; no merge, bypass, automation or SHA advancement. Verify the rule and SHA before every release and after each environment approval. The new lanes reject dispatch without explicit freeze approval, an active update rule and matching main; the existing lanes additionally retain their own exact-ref checks. The administrative freeze is a required owner action, not created by this PR. If main moves, stop: a zero-delta rerun at a different SHA is not qualifying Phase A evidence. Escalate for separately reviewed migration-state attestation; never weaken the 19-version guard.
2. Independently verify `supabase-production` requires distinct dispatch and approval by `oasisbaklawa2006` and `dineshmutrejabackup-cmd`, Prevent self-review active. Record backup/PITR recovery readiness, current full function inventory and 525 migration ledger. Record all 56 existing product-media object identities and metadata fingerprints, not only a count.
3. Confirm exact-version rollback archives for existing functions; historical artifacts labelled v45/v5/v21 are not current-version proof. Worker v24 and Consumer v9 completion records are Git-derived candidates supported by historical signed deployment/source-match evidence; the existing read-only capture MUST establish current live byte equality, exact metadata, omitted type-only provenance and restored archive closure before accepting them. A mismatch blocks cutover. v22 Content Interpret is a single-file legacy closure; preflight explicitly verifies the recursive downloaded inventory is exactly `whatsapp-content-interpret/index.ts` and no historical completion is used, then verifies the rollback archive. Any dependency or inventory change stops before deployment. Approve fresh archives independently and record run ID, artifact ID and inner tarball SHA-256 separately from outer ZIP digest.

## A. Database recovery certification (525 → 544; 558 canonical files)

Run 49304519015 at `012e708d92a37bf037b623cbff2b83f5765df369` applied exactly 19 pending versions, with zero pending and latest 20261214074500. Its upload 16762981286 (ZIP SHA-256 `a13a594db470e199119a63266572a76ee79efdbb2495a1eb1884349b1039ceb5`) is the immutable original application evidence. The post-apply count guard failed because 558 canonical files minus 30 reconciled canonical entries minus 19 excluded preview-only stubs plus 35 Production-only historical entries equals 544 physical Production records. Do not rerun the migration apply, edit migration history, or label the failed original workflow as successful.

Keep rule 29482455 active. A single independently reviewed governance-only recovery PR must be merged via a separately authorized, narrowly bounded freeze-maintenance window; restore the same active update restriction immediately, record both SHAs and the authorized interval, and forbid all other changes. The read-only certification requires the new main's first parent to be the original SHA and no changes under supabase/. Record the original run and rule IDs; snapshots are not proof of continuous historical enforcement.

Dispatch Production Migration Release at the independently approved new frozen SHA with `deploy=false`, `certify_existing=true`, `indusfood_cutover=true`, `release_sha=<NEW_FROZEN_SHA>`. Recovery runs as the restricted catalog-only observer in `supabase-production-readonly`, which may be denied SELECT on the rollout tables and `storage.*`. Catalog checks (held and publication RPC grants, rollout-table row level security and grants, customer contracts) are always mandatory. Row-level checks (rollout flags disabled, `product-media` bucket contract and `offline-collection-proofs` absence, object preservation) run only where the role can read them; otherwise the certificate records `verificationMode: restricted_observer_catalog_only` with those checks marked unverified and no object evidence, and they must be established by separate independent read-only evidence before the owner accepts Phase A. No baseline artifact input exists: no pre-apply inventory was captured before run 49304519015, and none may be fabricated. Preservation is asserted by read-only SQL instead: `product-media` keeps its exact bucket contract, exactly 56 objects pre-date 2026-12-14T14:05:28Z, none of those was modified at or after it, and later legitimate additions are allowed. The full object inventory (id, name, metadata, timestamps) and its SHA-256 are recorded in the certificate evidence; the original objects' content and metadata cannot be proven unchanged beyond their timestamps.

The recovery job uses the read-only environment, no Production management token, explicit read-only transactions and default read-only PostgreSQL sessions; the CLI is used solely for disposable local replay. It verifies the original archive bytes and successful apply step, exact 19-version delta, zero pending, current full remote ledger, matching freeze, schema semantic parity, 18 held mutator RPCs (no role may execute), the commercial publication RPC's intended authenticated-only posture with its rollout flag disabled, both rollout flags, proof bucket absence, product-media properties and the 56-original-object preservation invariant. It signs the certificate via GitHub artifact attestation. Recovery failure means Phase B remains blocked, not that migrations need reapplying.

## B. Seven named Edge releases only

Execute sequentially at the same frozen main SHA, after Phase A. Each named release must pass its read-only preflight, exact reviewed rollback capture, independent approval and post-deployment certificate before proceeding. For all seven lanes supply the same successful signed Phase A recovery run ID as db_prereq_run_id. Each independently verifies signature, workflow/run identity, current frozen SHA and rule ID before preflight and immediately after protected environment approval, before deployment. Use each lane's approved inputs; do not use a generic multi-function deploy.

1. catalogue-media-promote — verify first-deploy absence and publication gate.
2. catalogue-ai-copy — replace v48, preserve AI disabled and secret-change freeze, no provider spend.
3. ai-order-parse — replace v9, preserve JWT and provider boundaries.
4. whatsapp-packet-ai-worker — replace v24; preserve signed deployment source attestation.
5. whatsapp-packet-ai-consumer — replace v9; gateway JWT remains false, machine-secret checks and 15 healthy observation ticks remain mandatory.
6. submit-central-scan — replace v40, JWT true, WA-18 provider transport remains held.
7. whatsapp-content-interpret — replace v22, JWT true.

Never deploy send-whatsapp, send-whatsapp-automation, admin-create-draft (WA100 release gates can silence existing traffic), any other overlapping parity/pre-import function, any of the 15 Production-only functions, payment-provider-create-session, razorpay-webhook, retail-checkout, whatsapp-stage1b-cert-runner or display-device-config. Compare complete pre/post function inventory and ensure exclusions unchanged. Do not alter secrets, Easebuzz, QA, OTA, Figma or protected PRs.

## C. Verify and close separately

Read-only SQL: compare migration ledgers and schema, product-media object preservation, two finance rollout flags false, all 18 held OA-FIN-PAY-002 mutator RPCs plus separate policy publication RPC remain ungranted to public/anon/authenticated/service_role, offline-collection-proofs absent, WA-18 v2 claim service-role-only and v1 compatibility denial. Live Triage Producer and 3PGS full-store aggregates remain held; no activation, new orders, sends, payments or provider spend in smoke. Verify metadata/version/bundle and exact source closure (or independently verified deployment-time attestation for type-erased source) and gateway-specific 401 rejection. No authenticated synthetic scan: the claim may create a pending record before a 503. Missing CENTRAL_SCAN_* secrets remain held and no confirmed ingestion is authorized. Verify legacy v40 replaced by ACTIVE advanced JWT-enabled exact reviewed submit-central-scan before presenting Trace #49 for separate CODEOWNER closure. Never merge or close Trace in the cutover workflow.

## Failed post-write verification

Stop the sequence; preserve freeze, failed run, original immutable pre-write intent, reviewed rollback artifact and digest. Do not rerun deploy, relax pinned baseline, or auto-rollback. For either new lane independently approve a read-only `verify_existing=true, deploy=false` dispatch at the frozen SHA with original completed source_deployment_run_id, same Phase A run ID, rollback-approved flag, original approved preflight run/artifact and tarball digest. Original named deploy step must have succeeded; intent must match release/function/rollback/baseline/Phase A/candidate. Advanced live metadata, exact source/verified original-run attestation and gateway-specific negative probes must pass. If the write step failed or attestation/closure cannot be verified, stop for incident review and separately approved rollback from the verified archive. No rollback dispatch or automatic restore here. Preserve legacy WA-18 safety holds. Resume remaining functions only after owner accepts recovery evidence.

## Closeout

Archive all seven run URLs, release SHA, preflight/rollback IDs and digests, active versions, bundle hashes, source evidence, negative probes and post-cutover SQL/operational holds. Obtain separate final owner acceptance. Only then lift freeze; no auto-merge, OTA, finance/provider activation or Trace closure is implied.

---

## Stage 1 appendix — Apply-time check for migrations **after** `20261214074500`

Use this checklist when preparing a **subsequent** protected database release once Phase A is accepted (Phase A certificate: ledger max `20261214074500`, count **544**; **current readback (2026-12-21): 562 rows, latest `20261220130000`; pending `20261221080000` (#739) and `20261221090000` (#738)** — see [STAGE_1_CORE_RECONCILIATION.md](STAGE_1_CORE_RECONCILIATION.md#production-ledger-readback-supersedes-the-planning-assumption-above)). It reconciles the post-ceiling train with [#525](https://github.com/oasisbaklawa2006/oasis-supabase-core/issues/525) **release-collision** rules (open PRs blocking only when touching migrations ≤ release ceiling).

**Authoritative train table and issue mapping:** `docs/runbooks/STAGE_1_CORE_RECONCILIATION.md` §05a.

### Preconditions

1. Phase A recovery certificate accepted; no pending append-only versions through `20261214074500` on production.
2. Release SHA frozen on Core `main`; `scripts/check-no-open-migration-prs.sh` passes for that SHA’s ceiling.
3. No agent or automation dispatches `deploy=true` without owner approval in the governing conversation.

### Disposable local apply-time (mandatory)

On the **exact** release commit:

```bash
git checkout <RELEASE_SHA>
bash scripts/verify-local-schema-release-readiness.sh
```

Success proves zero-state replay of **all** canonical migrations (including the 16 versions after `20261214074500`), semantic manifest compilation, race harnesses, and full `supabase test db`.

Optional focused pgTAP (same `DB_URL` after `supabase start` / `db reset`):

```bash
export DB_URL="$(supabase status -o env | awk -F= '$1=="DB_URL"{sub(/^DB_URL=/,""); print}')"
supabase test db supabase/tests/p1_users_companies_rls_containment.sql
supabase test db supabase/tests/product_media_unapproved_metadata_guard.test.sql
supabase test db supabase/tests/20261101040000_customer_checkout_legacy_submit_quote_consent_barrier_v1.sql
```

### Production read-only preflight (no writes)

`Production Migration Release` with `deploy=false`, `release_sha=<RELEASE_SHA>`:

- `scripts/verify-production-migration-ledger.sh` — pending list must include only versions **>** the current Production latest on that SHA (today on `main` `0dc5e1d`: exactly `20261221080000` and `20261221090000`; `20261219193000`, `20261220120000`, `20261220130000` and the earlier train are already applied).
- `scripts/run-production-migration-overlay.sh --dry-run` — no destructive rewrite; append-only delta.

Report the pending version list in the release evidence. **Autonomous agents stop here.**

### Post-apply verification (owner-approved `deploy=true` only)

After protected apply:

- Pending append-only: `none`.
- Latest remote version equals newest file timestamp on the release SHA (currently `20261221090000` on `main` `0dc5e1d`).
- Expected after applying the two pending versions: 564 remote rows, latest `20261221090000`, pending `none` (Production is at 562 / `20261220130000` as of the 2026-12-21 readback).
- `scripts/verify-production-schema-semantic-drift.sh` clean.
- Contract smoke in workflow (`published_products_v1`, buyer price RPCs) passes.

### What this appendix does **not** certify

- Buyer Auth UAT or MSG91 Edge parity ([#525](https://github.com/oasisbaklawa2006/oasis-supabase-core/issues/525) remaining items).
- Closure of [#488](https://github.com/oasisbaklawa2006/oasis-supabase-core/issues/488) / [#484](https://github.com/oasisbaklawa2006/oasis-supabase-core/issues/484) — see `docs/evidence/CORE_488_QUOTE_CONSENT_CLOSURE_SCOPE.md` and `docs/evidence/CORE_484_PRODUCT_MEDIA_ANON_EXPOSURE_SCOPE.md`.
