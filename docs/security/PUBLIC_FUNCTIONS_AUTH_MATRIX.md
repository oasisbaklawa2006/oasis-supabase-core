# Public Edge Functions (`verify_jwt = false`): in-code authentication

Covers every function declared `verify_jwt = false` in `supabase/config.toml`, plus
every function deployed to Production with gateway JWT verification off (read from
Production metadata on 2026-12-23). Repository source is described here; **Production
keeps its previous behaviour until each function is released**.

| Function | verify_jwt (config / Production) | In-code authentication |
|---|---|---|
| `admin-create-draft` | not declared / false | Bearer user JWT (`auth.getUser`) and `users.role` in ADMIN, SUPER_ADMIN |
| `ai-gateway-proxy` | false / false | Bearer `AI_PROXY_SECRET`, digest comparison with no early exit |
| `banyan-central-parser` | false / false | Bearer service-role key, plain string comparison |
| `barcode-scan-ingest` | false / false | HMAC-SHA256 `X-Oasis-Signature` over idempotency key and raw body |
| `buyer-login-gateway` | false / false | **None.** Anonymous; returns account eligibility state. In-memory per-instance rate limit only |
| `generate-bi-monthly-ledger` | false / false | Finance/Admin user JWT, or Vault-backed `x-oasis-cron-secret` |
| `generate-rescue-ledger` | false / false | Finance/Admin user JWT, or Vault-backed `x-oasis-cron-secret` |
| `gifting-enquiries` | false / false | Connect bearer token, verified and scoped inside `gifting_enquiry_receive_v1` |
| `msg91-email-session` | false / false | MSG91 widget access token, verified with the provider server-side |
| `msg91-otp` | not declared / false | MSG91 widget access token, verified with the provider server-side |
| `msg91-session-bridge` | not declared / false | MSG91 widget access token, verified server-side |
| `msg91-webhook` | false / false | `x-msg91-webhook-secret` equal to `MSG91_WEBHOOK_SECRET`; 503 when unset |
| `notify-event` | **true** / false | Bearer service-role key, or internal-staff JWT |
| `oasis-ai-chat` | not declared / false | Bearer JWT (`auth.getUser`) and `is_internal_staff` |
| `payment-provider-create-session` | false / not deployed | Buyer JWT verified with Auth; `/callback` (browser return and webhook) verifies the Easebuzz SHA-512 hash. Production: live Easebuzz, off unless `EASEBUZZ_ENABLED=true` |
| `public-order-tracking` | false / false | Possession of the order's `tracking_token` (10+ characters). No rate limit |
| `razorpay-webhook` | false / not deployed | HMAC-SHA256 `x-razorpay-signature` over the raw body |
| `retail-checkout` | false / not deployed | Retail guest session token; issued after MSG91 phone verification |
| `send-email` | false / false | Service-role key, or JWT of internal staff / ADMIN |
| `validate-user` | false / false | Retired: always 410, no data access |
| `whatsapp-classify-intent` | false / false | Service-role key, or internal-staff JWT with `wa.intake.read` |
| `whatsapp-identify-sender` | false / false | Service-role key, or internal-staff JWT with `wa.intake.read` |
| `whatsapp-message-stitcher` | false / false | Bearer service-role key, plain string comparison |
| `whatsapp-operator-reply-consumer` | false / false | Vault-backed `x-oasis-worker-secret` |
| `whatsapp-packet-ai-consumer` | false / false | Vault-backed `x-oasis-worker-secret` |
| `whatsapp-route-packet` | false / false | Service-role key, or internal-staff JWT with `wa.intake.read` |
| `whatsapp-stage1b-cert-runner` | false / not deployed | Bearer `WA_STAGE1B_CERT_SECRET` (preview only) |
| `whatsapp-studio-inbox-bridge` | false / false | Bearer `BRIDGE_CRON_SECRET`, plain string comparison |
| `whatsapp-studio-inbox-webhook` | false / false | Meta `x-hub-signature-256` for `meta_whatsapp`; other payloads only if `ALLOW_TEST_WEBHOOK=true` |
| `whatsapp-webhook` | not declared / false | Meta verify token (GET) and `x-hub-signature-256` (POST) |

## Open items not closed by C-01

- `buyer-login-gateway` is an anonymous account-enumeration surface. It returns whether
  an email or phone is approved, pending, rejected or belongs to an employee.
- `public-order-tracking` has no rate limit.
- `banyan-central-parser`, `whatsapp-message-stitcher` and `whatsapp-studio-inbox-bridge`
  compare secrets with a plain string comparison.
- `send-email` lets any internal staff account send arbitrary content from the company address.
