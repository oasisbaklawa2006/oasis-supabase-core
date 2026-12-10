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
trap 'rm -rf -- "$stage_parent"' EXIT
gateway_stage="$stage_parent/gateway"

# Run immediately after each deploy, before proceeding to the next bundle.
verify_readback() {
  local slug="$1" source_root="$2" readback_dir
  readback_dir="$(mktemp -d "$stage_parent/readback-${slug}.XXXXXX")"
  python3 scripts/edge-function-source-manifest.py "$source_root" "$slug" \
    --output "$readback_dir/planned.json"
  supabase --workdir "$readback_dir" functions download "$slug" \
    --project-ref "$qa_ref" --use-api
  python3 scripts/edge-function-source-manifest.py "$readback_dir/supabase/functions" "$slug" \
    --output "$readback_dir/downloaded.json"
  cmp "$readback_dir/planned.json" "$readback_dir/downloaded.json"
  python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["closureSha256"])' \
    "$readback_dir/downloaded.json"
}

bash scripts/genie-qa/stage_buyer_login_gateway.sh "$qa_ref" "$gateway_stage"
rg -q 'state: "sign_in_gated", allowOtp: false' \
  "$gateway_stage/supabase/functions/buyer-login-gateway/index.ts"
supabase --workdir "$gateway_stage" functions deploy buyer-login-gateway \
  --project-ref "$qa_ref" --no-verify-jwt --use-api
verify_readback buyer-login-gateway "$gateway_stage/supabase/functions"
```

Keep the private runner shell and `$gateway_stage/gateway-source.json` until the gateway source readback and guarded-preflight smoke pass. Record both results before starting payment deployment.

### Payment

Run this block in the same verified shell only after the gateway results have been recorded.

```bash
supabase functions deploy payment-provider-create-session \
  --project-ref "$qa_ref" --no-verify-jwt --use-api
verify_readback payment-provider-create-session "$PWD/supabase/functions"
```

Record the payment source readback and held-state checks before starting media deployment.

### Media promotion

Run this block in the same verified shell only after the payment results have been recorded and the QA bucket checklist is verified.

```bash
supabase functions deploy catalogue-media-promote --project-ref "$qa_ref" --use-api
verify_readback catalogue-media-promote "$PWD/supabase/functions"
```

Gateway preflight is anonymous, and the Easebuzz callback must reach the handler without a buyer JWT. Payment session creation still verifies its bearer via Auth, then the eligible-company RPC. Callback authorization uses the sandbox signature and amount check. Media must report `verify_jwt=true` and separately verifies the reviewer. For each bundle, the `verify_readback` helper captures and compares the planned and downloaded manifests in a fresh private workdir, using the staged source root for the gateway and the pinned Core source root for payment and media. Record only the matching closure hash and function inventory metadata; stop on any mismatch. Verify that each other QA function's version, JWT flag, and checksum remain stable.

## 4. Runtime evidence before client unfreeze

1. Gateway returns `{ok: true, state: "sign_in_gated", allowOtp: false}` on a guarded preflight and sends no OTP. Keep real identity ambiguity distinct. Capture only response shape and authorizations.
2. Payment tests reject missing or invalid buyer identity. With the flag held, eligible requests and callbacks return unavailable. Within an approved sandbox window with `QA_EASEBUZZ_ENABLED=true`, capture a valid, signed sandbox success callback for a disposable order. Replay the same form with only its signature removed or changed, keeping the sandbox merchant key, success status, and all signed fields identical. Require HTTP 403 with `invalid_receipt`. Require HTTP 400 with `invalid_receipt` for a wrong content type. Before accepting a valid success callback for a disposable pending session, capture its QA session state and submit a wrong-amount callback with a correctly recomputed sandbox signature over the altered amount and the same transaction ID, merchant key and success status. Use the authorized sandbox signing path without logging the salt or signed payload. Require reconciliation to refuse the callback (not a signature failure) and verify that the QA session state and amount are unchanged. Then confirm the correctly signed callback for the stored amount succeeds, its replay is idempotent, and the 30-minute quote expiry is enforced. Verify sandbox reconciliation touches only the intended QA session record.
3. Media checks cover no bearer, non-reviewer, unapproved origin, and forged or stale claims. With an approved QA reviewer and disposable staged object, verify copy into the public bucket, reviewer-audited approval, claim state, and exact hero URL in `published_products_v1()`. A promoted nonhero must leave the hero unchanged.
4. If any stage fails, stop before deploying the next bundle. The owner reviews the recorded version and source before authorizing rollback. Confirm the prior QA bundle or first-deployment absence; treat provider flag rollback and Storage cleanup as separate actions.
