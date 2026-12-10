# Genie QA Gate 4 Edge release

**Held for separate owner authorization.** This runbook targets only `skhpmltfjgqitntkmclb`. Keep Central #736, Buyer #135, and AI Studio #321 frozen through runtime verification. The source for the three Edge bundles is Core commit `78e8e66be1e2d3c2bbf88aa5d556d8bba9005cae`.

## 1. Establish the DB and release baseline

- After independent review and merge of the Gate 4 migration, run the protected canonical QA forward process separately. Preflight the exact merged main against 546 migrations ending in `20261209160000`. Review and pin the fresh preflight archive, rehearse its restore, record independent evidence in Core #495, and obtain separate protected approval for the 547 apply. The prior archive was for the 540-state baseline. Verify the live ledger reaches 547 ending in `20261209170000`, the preservation fingerprint passes, and the Gate 4 grants are in force before starting the Edge release.
- There is no current protected QA deployment workflow for these three bundles. The gateway offline workflow only tests staging. The existing gateway release script is a first-deployment lane pinned to an absent gateway, a 516-version ledger, and historical function hashes. It rejects the current QA baseline. Obtain approval for a QA-only protected release lane using the commands below and its own independent approval, exact source/target checks, and source readback. Production release workflows are outside this runbook.
- Record the QA function inventory, JWT flags, bundle checksums, private source download for the current gateway v33, and confirmed absence or rollback source for each other function. Verify the runner holds the authorized QA management credential and fresh checked-out source. Keep credentials, fixture identities, backup content, and raw provider payloads out of logs and artifacts. Record metadata and closure hashes only.

## 2. Confirm QA configuration and create the destination bucket

Set or verify these in the QA project only, within the authorized release window.

| Surface | Required configuration |
| --- | --- |
| Runtime | `SUPABASE_URL=https://skhpmltfjgqitntkmclb.supabase.co` and the QA runtime `SUPABASE_SERVICE_ROLE_KEY`. Payment requires `SUPABASE_ANON_KEY`; media accepts it or `SUPABASE_PUBLISHABLE_KEY`. |
| Buyer gateway | The held branch is testable with provider activation off. A later, separately approved positive fixture test requires `QA_MSG91_PROVIDER_ENABLED=true`, `QA_MSG91_PROVIDER_AUTH_KEY`, and `QA_MSG91_TEST_PHONE_ALLOWLIST` with 2–8 unique comma-separated canonical Indian mobile numbers including the test fixture. The gateway also requires `MSG91_AUTH_KEY` and `OPENAI_API_KEY` absent for the positive path. |
| Easebuzz payment | `QA_EASEBUZZ_ENABLED`, `QA_EASEBUZZ_MERCHANT_KEY`, `QA_EASEBUZZ_SALT`, `QA_EASEBUZZ_FIXTURE_EMAIL`, and `QA_EASEBUZZ_FIXTURE_PHONE`. Keep the flag off until a separately approved sandbox probe. Use sandbox-only key/salt and a dedicated test contact with a 10-digit Indian mobile number. The code posts to `https://testpay.easebuzz.in/payment/initiateLink` and sets both callback URLs to `https://skhpmltfjgqitntkmclb.supabase.co/functions/v1/payment-provider-create-session/callback`. |
| Studio media | Set `AI_STUDIO_MEDIA_ALLOWED_ORIGIN` to the exact approved QA Studio origin, without a trailing slash or wildcard. Confirm Studio points to QA. |

In the QA project's Storage dashboard, create `product-media` if absent. Set it to **public**, with a 50 MiB limit (52,428,800 bytes) and MIME types `image/jpeg,image/png,image/webp,image/gif,image/avif,video/mp4,video/webm,application/pdf`. Confirm `product-media-staging` exists and is private. Before enabling Studio promotion, verify the destination's public reads and existing staff write policies are confined to the intended buckets. Stop for review if an existing bucket or policy differs from the approved configuration.

## 3. Protected deployment commands

Use Supabase CLI 2.110.0. Run from the exact committed source root after the separate QA release approval, with a QA-only authorized `SUPABASE_ACCESS_TOKEN` in the runner environment. The protected runner must take and compare function inventories before and after each deploy. Deploy one function at a time and verify the source closure before proceeding to the next one.

### Buyer gateway

```bash
set -euo pipefail
umask 077
qa_ref=skhpmltfjgqitntkmclb
expected_source=78e8e66be1e2d3c2bbf88aa5d556d8bba9005cae
test "$(git rev-parse HEAD)" = "$expected_source"
test -z "$(git status --porcelain)"
test -n "${SUPABASE_ACCESS_TOKEN:-}"

stage_parent="$(mktemp -d)"
cleanup_release() {
  chmod -R u+w "$stage_parent" 2>/dev/null || true
  rm -rf -- "$stage_parent"
}
trap cleanup_release EXIT
source_root="$stage_parent/pinned-source"
gateway_stage="$stage_parent/gateway"
plan_dir="$stage_parent/planned"
mkdir -m 700 "$source_root" "$plan_dir"

# Export only tracked bytes from the approved commit, never the live worktree.
# Keep this protected runner exclusive; no concurrent writers or other jobs.
git archive --format=tar "$expected_source" | tar -xf - -C "$source_root"
manifest="$source_root/scripts/edge-function-source-manifest.py"
bash "$source_root/scripts/genie-qa/stage_buyer_login_gateway.sh" "$qa_ref" "$gateway_stage"
rg -q 'state: "sign_in_gated", allowOtp: false' \
  "$gateway_stage/supabase/functions/buyer-login-gateway/index.ts"

# Freeze the source and all three planned manifests before any deployment.
python3 "$manifest" "$gateway_stage/supabase/functions" buyer-login-gateway \
  --output "$plan_dir/buyer-login-gateway.json"
python3 "$manifest" "$source_root/supabase/functions" payment-provider-create-session \
  --output "$plan_dir/payment-provider-create-session.json"
python3 "$manifest" "$source_root/supabase/functions" catalogue-media-promote \
  --output "$plan_dir/catalogue-media-promote.json"
cmp "$gateway_stage/gateway-source.json" "$plan_dir/buyer-login-gateway.json"
chmod -R a-w "$source_root" "$gateway_stage" "$plan_dir"
# If tooling requires writable source, stop and obtain a reviewed release-lane
# adjustment; do not unlock or regenerate the approved source/manifest.

verify_planned_source() {
  local slug="$1" functions_root="$2"
  python3 "$manifest" "$functions_root" "$slug" | cmp "$plan_dir/$slug.json" -
}

verify_readback() {
  local slug="$1" readback_dir
  readback_dir="$(mktemp -d "$stage_parent/readback-${slug}.XXXXXX")"
  supabase --workdir "$readback_dir" functions download "$slug" \
    --project-ref "$qa_ref" --use-api
  python3 "$manifest" "$readback_dir/supabase/functions" "$slug" \
    --output "$readback_dir/downloaded.json"
  cmp "$plan_dir/$slug.json" "$readback_dir/downloaded.json"
  python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["closureSha256"])' \
    "$readback_dir/downloaded.json"
}

verify_planned_source buyer-login-gateway "$gateway_stage/supabase/functions"
supabase --workdir "$gateway_stage" functions deploy buyer-login-gateway \
  --project-ref "$qa_ref" --no-verify-jwt --use-api
verify_planned_source buyer-login-gateway "$gateway_stage/supabase/functions"
verify_readback buyer-login-gateway
```

Keep the private runner shell and `$gateway_stage/gateway-source.json` until the gateway source readback and guarded-preflight smoke pass. Record both results before starting payment deployment.

### Payment

Run this block in the same verified shell only after the gateway results have been recorded.

```bash
verify_planned_source payment-provider-create-session "$source_root/supabase/functions"
supabase --workdir "$source_root" functions deploy payment-provider-create-session \
  --project-ref "$qa_ref" --no-verify-jwt --use-api
verify_planned_source payment-provider-create-session "$source_root/supabase/functions"
verify_readback payment-provider-create-session
```

Record the payment source readback and held-state checks before starting media deployment.

### Media promotion

Run this block in the same verified shell only after the payment results have been recorded and the QA bucket checklist is verified.

```bash
verify_planned_source catalogue-media-promote "$source_root/supabase/functions"
supabase --workdir "$source_root" functions deploy catalogue-media-promote \
  --project-ref "$qa_ref" --use-api
verify_planned_source catalogue-media-promote "$source_root/supabase/functions"
verify_readback catalogue-media-promote
```

Gateway preflight is anonymous, and the Easebuzz callback must reach the handler without a buyer JWT. Payment session creation still verifies its bearer via Auth, then the eligible-company RPC. Callback authorization uses the sandbox signature and amount check. Media must report `verify_jwt=true` and separately verifies the reviewer. All planned manifests are generated before the first deploy from the pinned commit export and its deterministic gateway staging output. The `verify_readback` helper compares only the downloaded closure against the already-frozen planned manifest; it never rebuilds the plan. Deploy from those same read-only source roots and recheck their closures immediately before and after each deployment. Record only the matching closure hash and function inventory metadata; stop on any mismatch. Verify that each other QA function's version, JWT flag, and checksum remain stable.

## 4. Runtime evidence before client unfreeze

1. Gateway returns `{ok: true, state: "sign_in_gated", allowOtp: false}` on a guarded preflight and sends no OTP. Keep real identity ambiguity distinct. Capture only response shape and authorizations.
2. Payment tests reject missing or invalid buyer identity. With the flag held, eligible requests and callbacks return unavailable. Within an approved sandbox window with `QA_EASEBUZZ_ENABLED=true`, use two distinct disposable QA orders/sessions, with separate idempotency keys and no real buyer funds or identities:
   - **Provider round-trip (session A):** complete an actual sandbox checkout and verify its legitimate signed callback reconciles the correct QA session. Capture the callback privately through the authorized sandbox evidence mechanism; never log raw payloads or credentials. Replay that form with only the signature removed or changed, keeping merchant key, success status and all signed fields identical; require HTTP 403 `invalid_receipt`. Require HTTP 400 `invalid_receipt` for wrong content type. Check the valid replay is idempotent.
   - **Pending-session amount contract (session B):** reserve a fresh disposable QA session through the normal authenticated session-creation endpoint; do not open its checkout URL or complete provider payment. Confirm it is unreconciled, unexpired and distinct from A, and record its stored amount and state before sending any callback. In the protected runner, use the authorized sandbox-only signing credentials to build two explicitly synthetic success fixtures for B. Match its transaction ID and the initiation fields from the pinned `qaBuyerPayment.ts` contract (merchant key, productinfo, firstname, dedicated fixture email and UDF fields). Compute each signature independently using that handler's reverse-hash contract: SHA-512 over the sandbox salt, literal success status and reversed ordered signed fields joined by the contract delimiter. The only differing signed field is the amount: a valid two-decimal amount unequal to B's stored amount for the negative probe, then B's exact stored amount for the positive control. Keep the salt and forms in the protected runner only. Do not complete checkout or permit an external success callback for B during this sequence.
   - Submit the correctly signed wrong-amount fixture **first** for B. Require HTTP 503 `payment_unavailable` (reconciliation refusal), not HTTP 403 `invalid_receipt`; verify B remains unreconciled and its stored amount and session state are unchanged. **A 503 plus an unchanged row is not sufficient:** before the correct-amount control, use an authorized private database check in the protected runner to invoke `reconcile_qa_buyer_payment_v1` for B with the same wrong `amount_minor` and a valid fixture payment ID. In a rollback-only transaction, assert SQLSTATE `22023` and exact message `PAYMENT_RECEIPT_MISMATCH`, then record that refusal with its private correlation/evidence reference (redacting session identity, credentials and callback fields). This must distinguish the amount-guard refusal from a timeout, transport error, database outage or other transient RPC failure; if the private check does not report the exact mismatch, stop and do not run the positive control. Stop if B was already reconciled, expires or changes unexpectedly. Only after both the HTTP negative probe and specific private mismatch evidence are recorded, submit the correctly signed fixture for the stored amount; require HTTP 200 and verify the expected QA reconciliation and idempotent replay. These synthetic contract results are not provider-payment evidence; retain the real sandbox round-trip from A separately. Verify reconciliation touches only the intended QA session records.
   - **30-minute quote-expiry check (session creation, not callback):** During the approved QA sandbox window, use a dedicated disposable QA buyer and order with a quote that reaches every reservation prerequisite in `20261209140000_qa_buyer_payment_reservations.sql:48-62`: the order is `CUSTOMER_APP`, belongs to the eligible buyer company, has an allowed unpaid/pending payment state and submitted/awaiting-advance/awaiting-payment status, maps to its company-owned promoted draft, has a matching quote fingerprint, a positive `advance_required` with at most two decimal places and an integer-cent value within the safe-integer limit, a nonempty checkout snapshot whose every line currency is `INR`, and a matching quote issue whose expiry is no later than issued time plus the quote TTL. Obtain and submit that valid INR quote while unexpired, then wait until its recorded `expires_at` is at or before the current time. Before the edge request, confirm no payment-session row exists. In the protected private runner, call `reserve_qa_buyer_payment_v1` for the same company/order/key/fingerprint inside a rollback-only transaction; assert SQLSTATE `22023` and exact message `PAYMENT_QUOTE_EXPIRED` (not `PAYMENT_QUOTE_CHANGED`, `PAYMENT_ORDER_FORBIDDEN`, or a missing/invalid quote refusal), and record the private evidence reference. If it returns a session or any other refusal, roll back and stop; do not count the probe. Then send one authenticated `POST /functions/v1/payment-provider-create-session` with `Authorization: Bearer <eligible QA buyer token>`, `Idempotency-Key: <fresh 16–128 character key>`, `Content-Type: application/json`, and body `{"order_id":"<submitted QA order UUID>","quote_fingerprint":"<expired 32-character fingerprint>"}`. Require HTTP 409 with `{"error":"payment_quote_or_session_conflict"}` **and** verify the specific private refusal was `PAYMENT_QUOTE_EXPIRED`. Confirm no payment-session row was created and no request reached Easebuzz `/payment/initiateLink`. Do not use an expired callback to test expiry because callback reconciliation does not enforce quote expiry. Keep the buyer token and provider credentials out of logs; stop if the quote is not demonstrably expired or any session/provider state changes.
3. Media checks cover no bearer, non-reviewer, unapproved origin, and forged or stale claims. With an approved QA reviewer and disposable staged object, verify copy into the public bucket, reviewer-audited approval, claim state, and exact hero URL in `published_products_v1()`. A promoted nonhero must leave the hero unchanged.
4. If any stage fails, stop before deploying the next bundle. The owner reviews the recorded version and source before authorizing rollback. Confirm the prior QA bundle or first-deployment absence; treat provider flag rollback and Storage cleanup as separate actions.
