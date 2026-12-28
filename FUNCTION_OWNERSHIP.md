# Function Ownership

## High Risk

### whatsapp-webhook

Owner: Legacy ERP / Central backend path
Risk: HIGH
Rule: Do not deploy unless there is an explicit approved ERP webhook migration plan.

Governed release plan: `docs/security/WHATSAPP_WEBHOOK_PRODUCTION_MIGRATION_PLAN_2026-09-27.md`.
Production execution path: `.github/workflows/whatsapp-webhook-production-release.yml`.
Governed rollback paths:
- historical v167: `.github/workflows/whatsapp-webhook-production-rollback.yml`;
- v168 pre-v169 baseline: `.github/workflows/whatsapp-webhook-production-rollback-v168.yml`.
- v173 pre-#461 callback baseline: `.github/workflows/whatsapp-webhook-production-rollback-v173.yml`.
- v174 pre-D1/D2 baseline (restored by the v174 forward-release lane): `.github/workflows/whatsapp-webhook-production-rollback-v174.yml`.
- v175 deployed D1/D2 baseline (captured by the next protected forward release and restored only under explicit rollback approval): `.github/workflows/whatsapp-webhook-production-rollback-v175.yml`.
- v179 deployed baseline of the 14 Nov 2026 governed release (live until the 7 Dec 2026 release; restored only under explicit rollback approval): `.github/workflows/whatsapp-webhook-production-rollback-v179.yml`.
- v199 deployed baseline: the 28 Dec 2026 governed release from `2e2048f` (run 52207270788), captured by the next protected forward release and restored only under explicit rollback approval: `.github/workflows/whatsapp-webhook-production-rollback-v199.yml`.
- v198 deployed baseline: the 24 Dec 2026 governed release from `bcb785a` (run 51454122946), captured by the next protected forward release and restored only under explicit rollback approval: `.github/workflows/whatsapp-webhook-production-rollback-v198.yml`.
- v196 deployed baseline: the 7 Dec 2026 governed release, first published as v180 with the same bundle (captured by the next protected forward release and restored only under explicit rollback approval): `.github/workflows/whatsapp-webhook-production-rollback-v196.yml`.

This function is connected to the existing WhatsApp/ERP flow. Accidental deployment may break live WhatsApp ingestion.

---

## Controlled / Allowed

### oasis-ai-chat

Owner: Oasis Supabase Core
Risk: Medium/High
Rule: Canonical source must remain in Core. Production deployment requires exact-head review and an explicit named-function release; never include it in a broad Edge deployment.

Production v87 uses `verify_jwt=false` only because the function validates the bearer token with `auth.getUser()` and requires `is_internal_staff(user_id)=true` before any paid provider call. Anonymous, invalid-token, and non-staff callers must remain fail-closed. The production v87 source captured on 2026-09-18 is the reconciliation baseline. Repository source may carry reviewed forward hardening only when the security ledgers explicitly mark it pending a dedicated governed deployment; the current repository adds fail-closed non-object request-body validation that is not yet claimed live.

---

### whatsapp-studio-inbox-bridge

Owner: Oasis Supabase Core
Risk: Medium
Rule: Safe to deploy manually for controlled tests after validation.

This function reads ERP WhatsApp rows and writes normalized records into AI Studio inbound storage.

---

### whatsapp-studio-inbox-webhook

Owner: Oasis Supabase Core
Risk: Low/Medium
Rule: Studio-only safe webhook/test harness. Not the production Meta callback.

---

### admin-provision-user

Owner: Oasis Supabase Core
Risk: High
Rule: Repository-ready governed staff/QA provisioning authority. Production first deployment is manual-only via `.github/workflows/admin-provision-user-production-first-deploy.yml` with `verify_jwt=true`. Rollback of a first deploy is function removal only via `.github/workflows/admin-provision-user-production-remove.yml` under separate approval. TV QA account creation remains an explicit post-deploy production mutation and is out of scope for the deploy lane.

---

### whatsapp-packet-ai-worker

Owner: Oasis Supabase Core
Risk: High
Rule: Trusted packet AI processor for durable dispatch jobs. Production deployment is manual-only via `.github/workflows/whatsapp-packet-ai-worker-production-release.yml` with `verify_jwt=true` and in-body service-role bearer enforcement. Requires successful Core #412 production migration release evidence before Edge deployment. Rollback redeploys the captured pre-release source artifact from the originating release run.

### whatsapp-packet-ai-consumer

Owner: Oasis Supabase Core
Risk: High
Rule: Scheduler-facing durable queue consumer invoked every minute by pg_cron with an in-body `x-oasis-worker-secret` check (`verify_jwt=false`). It bundles the worker source in-process, so a worker redeploy never updates it. Production deployment is manual-only via `.github/workflows/whatsapp-packet-ai-consumer-production-release.yml`: exact `main` SHA, pinned live baseline, complete bundled-closure pin, restorable pre-release capture, read-only preflight, `supabase-production` approval, non-mutating auth smoke, and a bounded read-only observation of consecutive healthy scheduler ticks. See `docs/runbooks/WHATSAPP_PACKET_AI_CONSUMER_PRODUCTION_RELEASE.md`.

---

## Deployment Rule

Default deployment command must specify the function name explicitly.

Approved example:

npx supabase functions deploy whatsapp-studio-inbox-bridge --project-ref tcxvcatsqqertcnycuop --no-verify-jwt

Prohibited casual deployment:

npx supabase functions deploy whatsapp-webhook --project-ref tcxvcatsqqertcnycuop

---

### gifting-enquiries

Owner: Oasis Supabase Core
Risk: High
Rule: Server-to-server Gifting website enquiry receiver (Central #677). `verify_jwt=false`; the Connect bearer token is the credential, verified and profile-bound inside `gifting_enquiry_receive_v1`. Production first deployment is manual-only via `.github/workflows/gifting-enquiries-production-first-deploy.yml` (environment `supabase-production`). It requires the `gifting_enquiries_v1` profile and the production Connect consumer `oasis_gifting_website_prod`.

### staff-alert-sender

Rule: Scheduler-facing sender for the staff alert queue (`verify_jwt=false`, in-body `x-oasis-worker-secret`). Off unless `STAFF_ALERTS_ENABLED=true`. See `docs/runbooks/STAFF_ALERT_SENDER.md`.
