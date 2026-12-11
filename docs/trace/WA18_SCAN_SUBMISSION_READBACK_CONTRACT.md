# WA-18 — Canonical scan submission and independent Central readback (candidate)

**Authority:** Core Edge `submit-central-scan` and three service-role-only ledger RPCs. This is a branch candidate, not a deployed contract. The pre-existing live Edge function v4 is **not assumed to match** this source; replace it only under a separately authorized deployment/capture process.

## Browser-to-Core

Supabase Edge JWT verification is required. The Edge handler verifies the bearer using Supabase Auth, resolves the operator and `session_id` from the verified token, and evaluates database-backed dispatch/security roles. It rejects unauthenticated users and grants **no** browser access to `ols_central_scan_submissions` or service-role RPCs.

- POST `submit-central-scan`: `{ "idempotency_key": "barcode_app|dispatch_gate|CTN-SO-2026-0001|<order-uuid>", "scan_history_id": "<owned-history-uuid>|null", "payload": { "source_app": "barcode_app", "scan_type": "dispatch_gate", "verification_type": "gate_check", "entity_type": "order", "order_id": "<order-uuid>", "order_number": "SO-2026-0001", "barcode_value": "CTN-SO-2026-0001", "expected_barcode": "CTN-SO-2026-0001", "verification_status": "verified", "scan_source": "barcode_app_gate_scan", "contract_version": "1.0" } }`.
- POST `submit-central-scan` readback: `{ "action": "readback", "idempotency_key": "<same key>" }`. This is **not** a direct table read: Core first enforces operator/session ownership and independently re-queries Central before returning a confirmed receipt.

Successful responses include `ok: true`, `status: "submitted"`, `readback_state: "confirmed"`, the **exact echoed** `idempotency_key`, a genuine `central_reference` and ISO `submitted_at`. Receipts must be nonempty, non-synthetic and contain no leading/trailing whitespace. Timestamp proof uses timezone-qualified ISO instants with up to six fractional digits, compared at microsecond precision; Core returns the persisted receipt and timestamp after independently verifying Central. Failed ingest/readback or unknown provider status returns a non-success result and preserves a retryable key. `duplicate: true` never bypasses readback verification.

## Core-to-Central (requires independently implemented Central provider)

The Edge gateway requires secret-only runtime environment variables `CENTRAL_SCAN_INGEST_URL`, `CENTRAL_SCAN_READBACK_URL` and `CENTRAL_SCAN_SHARED_SECRET`. They must **not** be committed, exposed in browser environments or silently provisioned into QA/Production. Both URLs must be HTTPS and match the exact administrator-configured `CENTRAL_SCAN_ALLOWED_ORIGIN` (scheme, hostname and port). Credentials, fragments, pre-existing query parameters and HTTP redirects are rejected. The origin must be provisioned only through the separately authorized release gate.

1. POST to ingest URL: raw JSON `{ "idempotency_key": "...", "payload": { ... } }`, signed by `x-oasis-signature` = lowercase hex HMAC-SHA256 over **exact raw request body**.
2. Central must atomically deduplicate by the full idempotency key in its own authoritative ledger (unique constraint and transactional business effect). An identical payload replay, including concurrent requests and retries after lost responses, MUST return the originally committed reference and timestamp, without a second business effect. A conflicting payload MUST return 409 without committing again; readback must always return the original receipt. Central must commit the scan only once, and respond with **raw JSON** containing `status: "submitted"`, `idempotency_key`, `central_reference` and `submitted_at`. `x-central-signature` must be lowercase hex HMAC-SHA256 of **exact raw response body** using the shared secret.
3. POST to the fixed readback URL with raw JSON `{ "action": "readback", "idempotency_key": "..." }`. The operation is read-only. `x-oasis-signature` is lowercase hex HMAC-SHA256 over `POST` + newline + URL pathname + newline + exact raw request body. The independently queried Central response must have the same fields, with an HMAC-valid response signature and matching key/reference/timestamp. No request-derived data enters the destination URL.
4. Only after a matching, independently signed readback does Core invoke `trace_scan_confirm_v1` and mark the local ledger `submitted/confirmed`. Trace independently invokes its authenticated Core readback request again before draining the offline queue.

**No provider-side Central ingest/readback implementation or compatible live credentials have been verified in this scope.** Until Central supplies the above, the Edge handler returns HTTP 503 and no success is certified. This is intentional.

## Database constraints

- The ledger has a global unique idempotency key. Claim is serialized under an advisory transaction lock; duplicate key replay by another operator, an active different session, or with a changed payload is refused. An identical submit from the same verified operator may atomically rebind to a new active Auth session only when the previous session is absent or expired; the narrowly scoped service-only recovery predicate checks both sessions. Old-session reads/confirms fail after rebind. Historical rows without a session cannot be recovered automatically.
- The persisted `created_by` and `operator_session_id` are checked at claim, confirmation and readback. The pipe `|` is reserved exclusively as a key separator, never permitted inside the barcode. Explicit null contract versions are rejected. A provided scan-history ID must already belong to the authenticated operator.
- `status='submitted'` requires a non-synthetic receipt, `submitted_at`, `readback_state='confirmed'` and `readback_confirmed_at`. The new constraints use `NOT VALID` so historical rows are not silently rewritten; forward changes are constrained.
- RLS stays enabled, with `anon` and `authenticated` ledger privileges revoked. The service role has only `SELECT, INSERT, UPDATE`, and only that role may execute the three ledger RPCs and the narrowly scoped session recovery predicate.

## Certification / deployment boundaries

The branch requires clean migration replay, pgTAP, Edge lint/typecheck, GitHub CI/security, CodeQL, Codacy zero issues, Snyk, CodeRabbit zero unresolved threads and independent approval before **any** merge. No Production/QA schema apply, Edge rollout, OTA, Easebuzz, Figma or Buyer PR #107 mutation is authorized. A green repository check does not certify the external provider or physical scanner UAT. Provider acceptance must exercise concurrent identical ingests, lost-response retries, payload conflicts and stable independent readback.
