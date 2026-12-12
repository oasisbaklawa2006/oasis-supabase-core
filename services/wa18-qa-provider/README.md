# WA-18 independent QA HTTPS provider (commissioning scaffold)

Code-only. No host, secrets, managed database changes or deployment authorized. Reuses Core's existing signed transport and versioned RPC adapter; no new schema or fallback evidence. Independent CODEOWNER review and protected QA 557 apply required.

## Deployment manifest
Dockerfile uses Node 22 with no third-party application dependencies. Build from repository root: `docker build -f services/wa18-qa-provider/Dockerfile -t wa18-qa-provider:reviewed .` (not executed here). Pin the reviewed image digest before deployment. Deploy only to a dedicated QA container with private port 8080 behind a trusted HTTPS ingress; preserve the exact configured Host and raw request bytes, reject cleartext public traffic, enforce request size/rate limits, disable body/header logging and automatic retries, and restrict outbound network to the pinned QA Supabase API. No public direct access to the container. No hosting integration is configured by this PR.

## Configuration
Use .env.example as a variable-name template, never commit populated values. Inject only separately approved QA credentials from the hosting secret store. The service accepts a QA-specific legacy service-role JWT whose ref/role are checked locally; the QA endpoint verifies the signature. No production URL or key, redirect, alternative RPC, custom PostgREST endpoint or synthetic receipt. The service fails closed unless WA18_PROVIDER_ENABLED=true. If the authorized QA environment uses only modern secret keys, stop for a separately reviewed credential strategy.

## Contract
POST /wa18/ingest and /wa18/readback exactly. Existing HMAC protocol, SHA256 raw-byte binding, canonical payload validation, signed committed receipt, SQL conflict 409. Readback is an independent RPC. No browser CORS, no public health endpoint (use private TCP health), no secrets in logs. All errors are generic; transport timeout can have an unknown commit outcome, so retry only the same signed bytes or read back. No automatic mutation retries.

## Commissioning hard gates
Confirm exact merged migration and 557 ledger, held function, preservation fingerprints, dedicated QA hostname and ingress controls, secret authority, separately authorized disposable claim/session, and prepared provider_contract_test.py. Run the script only in the approved protected context; then certify one durable evidence row and immutable receipt linkage via post_probe_readonly.sql. Never use real order keys. No canonical Edge activation or physical UAT is implied. The local tests mock the network; passing them is not managed QA acceptance.
