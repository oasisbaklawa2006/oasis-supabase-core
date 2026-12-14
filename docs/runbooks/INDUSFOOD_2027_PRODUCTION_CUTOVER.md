# Indusfood 2027 — governed Production cutover

Target: `tcxvcatsqqertcnycuop`. Source-only preparation is not deployment authority. No merge, dispatch, secret change or activation is authorized by this document.

## 0. Freeze and prepare

1. Certify and merge the reviewed release workflow PR through CODEOWNER, then record the final full Core main SHA and its green checks. Freeze that exact SHA BEFORE Phase A: an authorized administrator activates a main update-restriction ruleset, verifies it applies to main and independently records ruleset ID, SHA, freeze start and the no-bypass agreement. Keep the restriction active through ALL seven releases and final acceptance; no merge, bypass, automation or SHA advancement. Verify the rule and SHA before every release and after each environment approval. The new lanes reject dispatch without explicit freeze approval, an active update rule and matching main; the existing lanes additionally retain their own exact-ref checks. The administrative freeze is a required owner action, not created by this PR. If main moves, stop: a zero-delta rerun at a different SHA is not qualifying Phase A evidence. Escalate for separately reviewed migration-state attestation; never weaken the 33-version guard.
2. Independently verify `supabase-production` requires distinct dispatch and approval by `oasisbaklawa2006` and `dineshmutrejabackup-cmd`, Prevent self-review active. Record backup/PITR recovery readiness, current full function inventory and 525 migration ledger. Record all 56 existing product-media object identities and metadata fingerprints, not only a count.
3. Confirm exact-version rollback archives for existing functions; historical artifacts labelled v45/v5/v21 are not current-version proof. Worker v24 and Consumer v9 completion records are Git-derived candidates supported by historical signed deployment/source-match evidence; the existing read-only capture MUST establish current live byte equality, exact metadata, omitted type-only provenance and restored archive closure before accepting them. A mismatch blocks cutover. v22 Content Interpret is a single-file legacy closure; preflight explicitly verifies the recursive downloaded inventory is exactly `whatsapp-content-interpret/index.ts` and no historical completion is used, then verifies the rollback archive. Any dependency or inventory change stops before deployment. Approve fresh archives independently and record run ID, artifact ID and inner tarball SHA-256 separately from outer ZIP digest.

## A. Database release (525 → 558)

Dispatch Production Migration Release at the frozen main SHA with `deploy=true`, `indusfood_cutover=true` and `release_sha=<FROZEN_MAIN_SHA>`. Require independent protected-environment approval. Immediately before apply and after ledger verification Phase A records exact main SHA and active update-rule IDs in `indusfood-freeze-before.json` and `indusfood-freeze-after.json`; they must agree. The two new Edge lanes and Worker require those same records and currently active rule IDs. These snapshots do not prove absence of administrative bypass between observations; the independently approved no-bypass freeze remains mandatory. Archive successful deployment job, migration provenance and applied-version artifact, before/after migration lists, schema semantic parity and contract smoke. Require 33 applied versions, 558 remote versions, latest 20261214074500, zero pending, including 20261212033000, 20261212050000, 20261212050100 and 20261212090108. Verify product-media public, 52428800 bytes and exact eight MIME types; verify all original 56 objects remain with matching identifiers/metadata. No Edge deployment before Phase A acceptance.

## B. Seven named Edge releases only

Execute sequentially at the same frozen main SHA, after Phase A. Each named release must pass its read-only preflight, exact reviewed rollback capture, independent approval and post-deployment certificate before proceeding. For worker and both new lanes supply the same successful Phase A deployment run ID. Use each lane's approved inputs; do not use a generic multi-function deploy.

1. catalogue-media-promote — verify first-deploy absence and publication gate.
2. catalogue-ai-copy — replace v48, preserve AI disabled and secret-change freeze, no provider spend.
3. ai-order-parse — replace v9, preserve JWT and provider boundaries.
4. whatsapp-packet-ai-worker — replace v24; preserve signed deployment source attestation.
5. whatsapp-packet-ai-consumer — replace v9; gateway JWT remains false, machine-secret checks and 15 healthy observation ticks remain mandatory.
6. submit-central-scan — replace v40, JWT true, WA-18 provider transport remains held.
7. whatsapp-content-interpret — replace v22, JWT true.

Never deploy send-whatsapp, send-whatsapp-automation, admin-create-draft (WA100 release gates can silence existing traffic), any other overlapping parity/pre-import function, any of the 15 Production-only functions, payment-provider-create-session, razorpay-webhook, retail-checkout, whatsapp-stage1b-cert-runner or display-device-config. Compare complete pre/post function inventory and ensure exclusions unchanged. Do not alter secrets, Easebuzz, QA, OTA, Figma or protected PRs.

## C. Verify and close separately

Read-only SQL: compare migration ledgers and schema, product-media object preservation, two finance rollout flags false, all 18 held OA-FIN-PAY-002 mutator RPCs remain ungranted to public/anon/authenticated/service_role, offline-collection-proofs absent, WA-18 v2 claim service-role-only and v1 compatibility denial. Live Triage Producer and 3PGS full-store aggregates remain held; no activation, new orders, sends, payments or provider spend in smoke. Verify metadata/version/bundle and exact source closure (or independently verified deployment-time attestation for type-erased source) and gateway-specific 401 rejection. No authenticated synthetic scan: the claim may create a pending record before a 503. Missing CENTRAL_SCAN_* secrets remain held and no confirmed ingestion is authorized. Verify legacy v40 replaced by ACTIVE advanced JWT-enabled exact reviewed submit-central-scan before presenting Trace #49 for separate CODEOWNER closure. Never merge or close Trace in the cutover workflow.

## Failed post-write verification

Stop the sequence; preserve freeze, failed run, original immutable pre-write intent, reviewed rollback artifact and digest. Do not rerun deploy, relax pinned baseline, or auto-rollback. For either new lane independently approve a read-only `verify_existing=true, deploy=false` dispatch at the frozen SHA with original completed source_deployment_run_id, same Phase A run ID, rollback-approved flag, original approved preflight run/artifact and tarball digest. Original named deploy step must have succeeded; intent must match release/function/rollback/baseline/Phase A/candidate. Advanced live metadata, exact source/verified original-run attestation and gateway-specific negative probes must pass. If the write step failed or attestation/closure cannot be verified, stop for incident review and separately approved rollback from the verified archive. No rollback dispatch or automatic restore here. Preserve legacy WA-18 safety holds. Resume remaining functions only after owner accepts recovery evidence.

## Closeout

Archive all seven run URLs, release SHA, preflight/rollback IDs and digests, active versions, bundle hashes, source evidence, negative probes and post-cutover SQL/operational holds. Obtain separate final owner acceptance. Only then lift freeze; no auto-merge, OTA, finance/provider activation or Trace closure is implied.
