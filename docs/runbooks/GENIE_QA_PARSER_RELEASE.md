# Genie QA parser commissioning — proposed, not deployed

Owner requested one final Android UAT, not production activation. Target only `skhpmltfjgqitntkmclb`. Current source base `644212e3ab48f155b55c608dc3e4dc625038b10a`. Live QA: 533 migration versions through 20261126060000, eligible-buyer RPC and PT409 present, three existing auth functions ACTIVE, parser absent. Keep existing shared QA protected state, all production data and AI-copy v46 / OPENAI_API_KEY untouched.

## Release
Review this candidate independently; validate the protected genie-qa-bootstrap environment and restricted QA management credential GENIE_QA_PARSER_MANAGEMENT_TOKEN (do not reuse production credentials). Before any protected deployment, owner/provider reviewer must record QA-only Gemini key provenance, permitted model, spend cap, retention and synthetic test authorization in Core #495. Secret name GEMINI_API_KEY must be present; no key values logged. The approval_reference binds to a real issue comment, not automated proof of approval. First dispatch on exact current reviewed main with deploy=false; review artifact and provider policy. Then separate deploy=true protected approval. The workflow repeats preflight, requires the exact three existing auth function identities, deploys only ai-order-parse, verifies JWT and byte-identical closure. No database changes or secret writes. If any drift, fail closed; never auto-accept version or provider policy changes. Rollback of first deployment is authorized removal of this named QA function only after checking exact deployed identity, and return client activation to off. Do not automatically delete other functions or mutate identities/cart.

## Smoke
Only the protected `genie-qa-parser-smoke.yml` workflow may initiate authenticated provider calls. No direct script entry point is authorized. Run negative HTTP certification with the reviewed parser pin and the server access hold intact **before** provisioning additional smoke sessions; its exact one-session/refresh-token baseline must not be silently changed. If it has already drifted, require a separately reviewed baseline. The fixture manifest must pin all four reviewed hashes (PNG/PDF/WAV plus canonical repository XLSX); its independently approved SHA-256 becomes the protected manifest variable. Provider timeout/quota and actual cross-company cart rejection require separate runtime evidence. No final APK until all acceptance gates pass.

## Review hardening
Deploy requires immutable prior successful exact-SHA preflight run/artifact IDs, current baseline/source/state comparison, and read-only 17-table protected state census with canonical 533-version ledger. The QA management token remains separately scoped; provider approval is independently reviewed, not inferred from a comment ID. Credential-free PR tests cover secret/function inventory drift and smoke result/identity rejection. No runtime execution implied. A QA session inventory of one observed earlier is insufficient for the three independent sessions; use only governed existing-session/auth test procedures.

## Independent provider and exclusive-writer approvals
Before preflight, the protected environment reviewer independently approves the QA-only Gemini credential, model, budget and retention. Configure GENIE_QA_GEMINI_APPROVED_DIGEST (secret, the management API's credential digest, not key bytes) and GENIE_QA_GEMINI_APPROVAL_REFERENCE (protected variable matching the reviewed Core #495 comment reference). Never print or archive the digest or key. Rotation requires a new approval and new preflight. The provider owner must independently verify actual credential custody and policy. For deployment, set GENIE_QA_WINDOW_APPROVER to the independently authorized reviewer login and provide exclusive_window_reference for that person's Core #495 comment. Comment must contain exact lines QA-PARSER-EXCLUSIVE-WINDOW, MAIN-MERGE-FREEZE, release_sha=<exact main>, preflight_run=<run ID>, `expires_at=YYYY-MM-DDTHH:MM:SSZ` (no fractional seconds; for example, `expires_at=2026-12-04T12:20:00Z`). The original comment must remain unedited; it must be issued within 60 minutes, expire within 60 minutes, and remain valid through readback. Reviewer must verify external dashboard/CLI/API/agent writers and main merges are frozen for the entire window. This is a verified human attestation, not a platform lock. No dispatch without actual exclusion. No fabricated attestation.
Exact six-file source set, successful canonical workflow attempt and exact artifact name are enforced. A deployment attempt triggers a best-effort capture of sanitized observed parser metadata. A missing observation never proves the write failed; use the durable pre-write intent artifact and inspect live state before retry or rollback. Preserve the failure status. Before subsequent negative HTTP certification, independently review the deployed parser ID/version 1/bundle digest/JWT/source evidence and set protected GENIE_QA_APPROVED_PARSER_BUNDLE=<id>:1:<bundle_sha256>. Default negative workflow continues to reject any fourth function; do not auto-pin or accept arbitrary live versions. Run smoke only with QA_APPROVED_MANIFEST_SHA256 recorded independently in the reviewed provider approval, not calculated from the local fixture folder at execution time. Both RPC definitions, ownership and execution grants are included in preservation evidence. No real provider usage or owner authorization is established by these source changes.

## Additional approval bindings
The preflight evidence now contains a keyed credential tag, not the secret or its raw digest. Set independent random 32-byte hex `GENIE_QA_CREDENTIAL_TAG_KEY` in the protected environment; a rotation of either credential or tag key invalidates the reviewed preflight. The RPC definitions, owner, exact ACL and effective execution grants are pinned to reviewed candidate values (eligible definition matches 20261113120000; cart CAS uses existing CAS_HASH). Re-review those pins if the approved QA baseline changes. A writer window must have at least 900 seconds remaining immediately before the bounded 240-second CLI deploy; the original deadline is rechecked after source and database readback. An attempt marker is retained even when live inventory cannot be retrieved. Timeouts do not prove the remote operation was cancelled: inspect the live function before retry/rollback. The approved fixture manifest now includes the repository XLSX fixture hash and all fixtures are validated before any request. JWT smoke distinguishes gateway rejection from parser unauthorized. No provider or release authorization is inferred from these changes.

## Protected authenticated smoke workflow
The one-shot lifecycle candidate below supersedes the former manually supplied three-JWT smoke instructions once reviewed and merged. Do not dispatch the older workflow with an unseeded ledger or attempt to activate the held parser manually.

## Mandatory environment and activation hold
Before any protected workflow is used, an owner must configure the existing `genie-qa-bootstrap` GitHub environment to allow **only main** (custom selected branch rule, not all protected branches), retain independent required reviewer and prevent self-review. Verify the QA credential names are scoped solely to this environment, not duplicated at repo/org level. This repository code cannot change or attest the actual environment setting. Keep this as a blocking owner prerequisite.

The server denies QA parsing unless `GENIE_QA_PARSER_ACCESS` contains an exact JSON object with two independently reviewed synthetic buyer UUIDs in `users` and a UTC `expires_at` (maximum one hour remaining). Unknown projects deny; the canonical production URL retains existing eligibility logic, with no production deployment authorized. Both `GENIE_QA_PARSER_ACCESS` and `GENIE_QA_SMOKE_RUN_ID` must remain absent through preflight, deployment, readback, negative HTTP certification and protected smoke dispatch. The owner must not manually create either setting or pin `GENIE_QA_APPROVED_ACCESS_DIGEST`. Configure only the independently approved preflight HMAC tag as `GENIE_QA_APPROVED_CREDENTIAL_TAG`; the protected lifecycle computes its own run-bound access digest and creates both settings only after the exact ledger insert is staged in a serializable transaction. The Management API list response uses `value` for the returned SHA-256 digest. Never log raw secret digests or access content. The protected lifecycle validates its computed binding before/after calls and revokes both settings during finalization; physical-device activation requires separate approved access and budget. Do not authorize real buyer data. The deploy job reserves at least 20 minutes of its 30-minute limit and uploads durable possible-write evidence before the write, with actual attempt marker retained separately; a possible-write marker is not proof a command ran. Main is rechecked at the deploy and smoke boundaries, and an independently attested main merge freeze is required throughout. No actual environment setting, credential, allowlist or activation was changed by this PR.

## Held-handler negative certification
When the reviewed parser bundle is pinned, the protected negative workflow requires `GENIE_QA_HELD_BUYER_JWT` from the existing approved eligible synthetic QA session. No minting, login, refresh or extra session is authorized by this check. It verifies the real session and company eligibility, then sends only `{mode: text}` without text to the actual held handler. The exact handler 401 unauthorized is required; gateway denial or input-validation 400 is a failure, and malformed input cannot call Gemini. Verify the hold and exact inventory again after the probe. Do not enable QA access until this gate passes. Offline actual-handler regression uses an injected synthetic transport: the same eligible identity is denied while unlisted, then succeeds when listed; no network or paid calls. Independent reviewer must still verify live deployment and owner environment settings.

## Proposed separately authorized disposable held-parser lane
If the historic device access JWT is no longer valid or cannot be provided via an approved custody path, the new explicit authorization `AUTHORIZE-GENIE-QA-DISPOSABLE-NEGATIVE-HTTP-WITH-HELD-PARSER` is a separate candidate, not a fallback or approval of the original-session requirement. It requires the exact approved parser bundle pin, no existing held JWT supplied, intact original one-session fingerprint, absent parser activation and independent environment approval. It reuses the already-governed single ephemeral eligible synthetic buyer inside the scratch PT409 probe. That genuinely authenticated principal must resolve to the pinned synthetic company and receive exact handler HTTP 401 `{"ok":false,"error":"unauthorized"}` on missing text before PT409. The token never leaves scratch memory. No device session renewal, new permanent account, parser enablement or Gemini call; cleanup and all 17 table fingerprints still required. The original authorization and original held JWT path remain unchanged; the alternative requires explicit owner and independent reviewer acceptance of the changed test principal. This is generic eligible-buyer access-hold evidence, not physical-device or original Buyer A session certification. No merge, deployment or execution without separate gates. Existing MSG91 invalid-token verification still belongs to the original full-negative workflow and must be separately permitted as before.

## Candidate v2 budget foundation (not a deployable release)
The source-only candidate adds a private single-window ledger in scripts/genie-qa/parser_budget_candidate.sql (NOT a canonical migration) and a service-role-only invoker RPC. The six user/company/raw-body digest slots are one-use bits, locked atomically by the database; each reserves the entire three-attempt allowance before provider egress and is never refunded. Exact expiry is bound to the QA allowlist. Only the QA handler uses this ledger, fails closed on missing/ambiguous reservation, and checks the captured run and access policy before each Gemini attempt. Production behavior is unchanged. The QA body cap is 1,500,000 bytes; all approved media are <=1 MiB. The existing smoke runner must be updated to serialize each approved raw body deterministically and provision the matching five digests (text shared by two buyers), run ID and expiring policy via a separately protected procedure. This source candidate does not provision identities, seed the ledger, alter live schemas or deploy v2. Before any merge/release, independently review new RPC grants and RLS, exact hosted SQL target and recovery plan, v1 bundle rollback, v2 exact source and version pin, isolated schema census/delta, run identity custody, actual provider limits, and complete three-session provisioning/cleanup and negative gate recertification. No production deploy, API call, activation or canonical migration is permitted by this candidate. Local tests are not hosted or runtime evidence.

### Candidate hardening and deterministic fixture plan
The server-side bitmask cannot be cleared even by a direct UPDATE using service_role; the trigger requires each transition to add exactly one unused bit. The QA handler caps streamed request bytes before decoding, and independently limits the provider transport wrapper to three attempts regardless of future adapter changes. `parser_request_plan.py` and smoke transport share the exact deterministic UTF-8 request serialization; the ordinary PR fixture-plan job reads the pinned candidate artifact and canonical workbook, validates each digest against the pinned manifest, and emits five request digests only. The text digest is shared by A and B, but their slots are different. This is data-only planning, not reviewer approval or actual runtime budget seeding. Hosted SQL apply, v2 deployment, credential pin changes and the protected disposable session lifecycle are still expressly prohibited until separately implemented and reviewed.

### Protected v2 upgrade candidate
`genie-qa-parser-budget-upgrade.yml` is a main-only protected manual workflow. Its false/default preflight binds exact current main, the actual v1 ID/version/digest, independently configured credential tag, absence of both access and smoke run secrets, original 533-version/17-table state, absent budget schema/RPC, candidate manifest and exact deployed v1 closure versus immutable rollback source `3328c1e4854dee201fdb955c5474c63dd5c631b1`. No provider call. It must produce an exact-head successful preflight artifact and independent review; the true upgrade requires explicit authorization, that artifact/run, and a fresh writer-window attestation. It applies only the empty QA budget schema in a serializable direct-QA TLS transaction, validates exact catalog and effective grants before commit, and rechecks the protected census; then deploys only the held parser. v2 must retain function ID, be version 2 with JWT true and new digest, and match the full candidate closure. If the job fails after any write, keep both access/run secrets absent, preserve evidence and reconcile live state; do not blindly retry, drop objects or assume rollback. v1 rollback source is verified, but actual recovery deployment is separately protected and must account for a new function version. No rollback deploy is automatic. Once independently reviewed, pin the new v2 bundle explicitly and rerun the protected held-parser negative gate. The updated paid-smoke inventory requires the exact reviewed v2 pin and rejects v1; this change alone does not authorize or enable paid smoke. The separate three-session provisioning/seed/activation/cleanup workflow remains required before paid smoke. No new secrets are required for this held upgrade, and no schema change is a canonical migration.

### One-shot disposable smoke lifecycle — source candidate, not runtime acceptance

The protected main-only workflow `genie-qa-parser-smoke.yml` now proposes two distinct explicit authorizations: `AUTHORIZE-GENIE-QA-SIX-SLOT-PAID-SMOKE` and `AUTHORIZE-GENIE-QA-SMOKE-CLEANUP`. Both require a unique run UUID (original run UUID for cleanup), current exact main SHA, a fresh unedited independent Core #495 comment and `genie-qa-bootstrap` approval. Paid smoke also requires a successful held-v2 negative run on that same main, exact approved synthetic artifact and manifest, the approved v2 bundle/credential tag, an isolated QA-only service-role credential in protected secret `GENIE_QA_SMOKE_SERVICE_ROLE_JWT`, and actual independent Gemini-only restriction, INR 100 hard-cap and data retention evidence. Do not paste keys or JWTs into comments or logs. The old device session is never read, refreshed or replaced.

**Protected variables (paid smoke only).** In the `genie-qa-bootstrap` environment, an owner configures these four values from the independently reviewed provider approval, never from the local fixture folder or a value computed at dispatch time: `GENIE_QA_SMOKE_FIXTURE_RUN_ID` (successful fixture-plan run ID), `GENIE_QA_SMOKE_FIXTURE_ARTIFACT_ID` (its `genie-qa-reviewed-synthetic-fixtures` artifact ID), `GENIE_QA_SMOKE_MANIFEST_SHA256` (the approved 64-hex fixture manifest digest, which must equal `manifest_sha256=` in the review comment) and `GENIE_QA_SYNTHETIC_SMOKE_APPROVED=true` (set only after the synthetic-only, Gemini-only, INR 100 cap and retention approvals are independently verified). The workflow reads all four as variables; if any is missing or malformed, a paid dispatch stops before preparation with no remote write. Cleanup/recovery does not use them.

**Approval lifetime.** Preparation requires at least 2,100 seconds (35 minutes) of the approval to remain when it starts, and the approval may not outlive one hour from posting. A 25-minute approval therefore always fails. Post the approval with `expires_at` far enough out to leave at least 35 minutes at preparation start, plus the time for workflow dispatch and `genie-qa-bootstrap` environment approval, all within the one-hour maximum. Preparation then fixes the one-shot window at the earlier of 23 minutes and the approval expiry minus 600 seconds.

The candidate provisions three run-tagged synthetic Auth identities in the two fixed QA companies (A/B) and an ineligible principal, verifies actual authority and RLS cart visibility, seeds the single immutable run window with exact five serialized request digests, activates only the two approved principals, executes six bounded positives and the negative/replay/cross-buyer checks, then removes access and temporary identities in an unconditional finalization step. The workflow separates protected preparation and finalization from a fixed unprivileged smoke transport step: only the latter receives the public key and three disposable buyer sessions, never the management, database, service-role or GitHub credentials. The handoff is bound to the exact run and release in a bounded owner-only runner-temporary directory (0700, files 0600), is excluded from artifacts and logs, and is removed during finalization. Preparation stages and verifies the immutable row, completes activation readback and private handoff, and rechecks the deadline before committing as the last remote setup operation. The handoff budget is explicit and derived from the transport gate: the probe step needs 1,000 seconds plus a 30-second reserve (1,030 seconds) remaining when it reads the handoff, and preparation requires 1,150 seconds remaining immediately before commit, leaving 120 seconds for the commit and the step transition. Preparation also requires 1,280 seconds at the start of seeding (1,150 plus a 130-second budget for staging, review and main re-verification, secret activation and inventory readback), and a clock that crosses 1,150 seconds during an otherwise successful setup rolls the uncommitted row back. Slower than the 120-second handoff fails closed in the transport after commit; the committed singleton is retained as evidence and never reset, so start a new reviewed run. Before commit, the row is invisible to the reservation RPC; the existing provider gate denies every request. Setup failure rolls back only the uncommitted insert, never a committed or ambiguous row. A separate run/release-bound owner-only digest record is written before activation, enabling management revocation in finalization without a database read. It contains only SHA-256 digests of this lifecycle's own run-bound `GENIE_QA_*` settings (not provider or credential digests) plus the run ID and release SHA. A digest-only copy is uploaded as the `genie-qa-smoke-revocation-<run_id>-<attempt>` artifact even when preparation or finalization fails, so separately authorized recovery can read it when no ledger row was ever committed. If revocation fails, finalization keeps the local record rather than destroying it. Preparation failures attempt immediate compensation; finalization also reconciles failed probes and validates the original held-inventory fingerprint. If hard runner termination loses the local proof before commit, independently reconcile the exact run-owned access binding before recovery; never delete foreign secrets or reset a ledger. A 50-minute job reserves time for preparation, a maximum 1,100-second probe window and a separate 600-second finalization budget. No child-process execution from the lifecycle script. The consumed singleton ledger is retained as evidence; no retry, reset or refund of slots. Cancellation or ambiguous remote outcomes require independent review and scoped recovery, not a blind rerun. Cleanup authorization must match original run markers and only delete matching access digests. A hard runner termination may prevent automatic cleanup; reconcile and use the separate recovery procedure before any further release.

The independent review comment must include exact lines `QA-PARSER-EXCLUSIVE-WINDOW`, `MAIN-MERGE-FREEZE`, `QA-GENIE-SIX-SLOT-SMOKE-APPROVED`, `release_sha=<current-main>`, `run_id=<uuid>`, `negative_run=<id>`, `fixture_run=<id>`, `fixture_artifact=<id>`, `manifest_sha256=<digest>`, `provider_cap_inr=100`, `gemini_only=true`, `synthetic_only=true`, `provider_retention_reviewed=true`, and `expires_at=<UTC timestamp>` no more than one hour from posting. These declarations are permitted only after actual independent verification; a budget alert is not a hard cap. Cleanup uses `QA-GENIE-SMOKE-CLEANUP-APPROVED` in place of the paid-smoke line, binds the original run UUID and current main SHA, and omits the negative/fixture/provider lines. Before obtaining fresh cleanup approval and dispatching recovery, verify by read-only inspection that the original ledger window has expired (or no ledger row exists). An unexpired original ledger blocks separate recovery; the in-run finalizer remains responsible for immediate revocation. Leave negative_run_id blank for recovery. When the original run left access settings behind but no ledger row, also supply `revocation_record_run_id` (the original run's ID) and `revocation_record_artifact_id` (its `genie-qa-smoke-revocation-*` artifact). Recovery verifies the record is for that exact run UUID, then revokes only the `GENIE_QA_*` settings whose current digests match that record, and refuses any other value as foreign. A ledger row that disagrees with the record is also refused. Recovery never commits, resets or deletes a ledger row to reconstruct proof, and without a record or ledger row it revokes no settings. No real provider timeout or quota depletion is induced by this candidate: injected timeout and quota tests exercise the exact handler and adapter source offline, distinct from hosted provider behavior. Final acceptance requires independently verified live smoke and cleanup, not just source/CI success.

## Secret-induced function version recycles — reviewed repair candidate

Supabase documents that changing project secrets recycles every deployed Edge
Function and increments all version counters without changing source:
https://supabase.com/kb/troubleshooting/edge-function-versions-increment-across-all-functions-after-updating-secrets-cabff3
Run 47534506607 exposed the old lifecycle's contradictory assumptions: it
created its two temporary access settings, then demanded the pre-write versions.
The compensating deletion increments all counters again. No paid probes ran.

This candidate's starting metadata is explicitly source-pinned in
`parser_function_versions.py`: buyer-login-gateway 14, msg91-otp 22,
msg91-session-bridge 20, ai-order-parse 4. All function IDs, content SHA-256s,
ACTIVE states and JWT flags match the independently observed QA metadata after
the failed attempt. Version 4 still contains the approved budget-v2 parser code;
platform version and application protocol revision are different concepts.
These observations are an evidence submission, not independent approval.

Do not merge under the Core freeze or change protected variables merely because
these offline tests pass. Independent review must reconcile the actual held
inventory, all 17 table fingerprints, absence of access/run secrets and empty
budget window, and approve this exact starting metadata and unchanged source
closures. After an owner-authorized merge/refreeze, set the protected parser pin
to the independently reviewed starting pin from this module, run fresh negative
HTTP certification on the new exact main (using the separately approved
held-parser principal), and only then obtain a fresh paid-smoke writer window.
Historical version-1/2 release and negative paths retain their exact old pins;
this new starting inventory is selected only by the exact reviewed version-4 pin.
No parser deployment is needed or authorized by this repair.

Within a run, successful POST and DELETE responses each permit exactly one
counter increment across the same four code identities. Private no-follow,
owner-only records bind those operations to the original run UUID and release
SHA. POST intent is recorded before the request; an uncertain outcome never
counts as success. The active snapshot requires exactly one completed POST,
exact run-secret digests, the independently approved provider credential tag,
and identical function identities/hashes/JWT flags before and after readback.
Cleanup still revokes only exact run-owned digests and removes its verified
identities even if the code/version readback fails. Final held certification
requires the exact recorded counter delta, no active settings, and the original
secret inventory and protected database baseline. No arbitrary increase,
version reset, hash-only acceptance, or disabled drift guard is permitted.

A failed/ambiguous POST, hard interruption, changed code, extra recycle or lost
private phase proof remains a NO-GO even when revocation itself succeeds.
Separate recovery can still revoke proven own settings without guessed version
history, but must not report a complete preservation certificate if the reviewed
version history cannot be reconciled. Preserve its existing digest-only artifact
and inspect the held metadata before any further run. A completed POST/DELETE
changes the starting versions permanently: never blindly retry or update a pin
from observed values without new independent review. The singleton ledger is
never reset, deleted or refunded by this repair.

Protected environment secret `GENIE_QA_PARSER_MANAGEMENT_TOKEN` must have Edge
function secrets read/write on the isolated QA project only; project settings
remain read-only and existing function-management permissions stay unchanged.
`GENIE_QA_SMOKE_SERVICE_ROLE_JWT` must be the isolated QA legacy service_role
JWT, not a JWT signing secret, anon key, modern sb_secret key or production key.
The source checks both credentials before temporary access is enabled. Actual
permissions and key custody still belong to the protected independent review.

Track 1 acceptance still requires real six-slot results, denials/replay/company
isolation, revocation, identity cleanup and preservation evidence. This source
repair does not clear Track 2 WhatsApp production or Buyer build/device UAT.

## Held QA v11 replacement from #665

Use `genie-qa-parser-release.yml` with `replace_held=true`, current reviewed
`main` as `release_sha`, and `Core#495:QA-PARSER-APPROVED:7454572538` as the
provider approval reference. Start with `deploy=false` and leave the three
deployment evidence inputs empty. The protected preflight verifies the held
v11 identity and exact four-function inventory, the old and candidate source
closures, Gemini credential binding, the 17 protected fingerprints, and the
expired diagnostic and smoke histories.

For `deploy=true`, supply that exact successful preflight run and artifact,
and the independently authored Core #495 approval comment ID. Use the same
writer-window lines documented above and add
`QA-PARSER-V11-REPLACEMENT-APPROVED`. Keep the main merge freeze and exclusive
QA writer window in effect through readback. The release replaces only
`ai-order-parse`. It requires v12 with the same function ID, JWT verification
enabled, a changed bundle SHA256, exact candidate source closure, and unchanged
sibling functions, credentials and database state. If the write result is
uncertain, reconcile QA metadata and read back the source before authorizing a
recovery.

Dispatch `genie-qa-negative-http.yml` on the same `main` with
`AUTHORIZE-GENIE-QA-DISPOSABLE-NEGATIVE-HTTP-WITH-HELD-PARSER` and
`replacement_run_id` set to the successful deployment run. The negative
workflow takes the expected bundle SHA256 from the deployed-and-verified
artifact and compares it against live QA. It uses the existing disposable
synthetic buyer and its cleanup checks. No environment pin hand edit is needed
for this negative path. This release preserves the spent reservations. A new
protected six-slot workflow needs independently approved budget authority and
an exact deployment/negative-run binding before it can execute.

## Final v12 six-slot certification

The protected final run uses `7d0e61c9-9158-47fb-b15b-3556b76f35e2` and
`AUTHORIZE-GENIE-QA-SIX-SLOT-PAID-SMOKE`. The Edge Function stays on the exact
v12 source and JWT setting attested by deployment run `47752309957`. After
merging this change, first run negative HTTP on the new exact main SHA with
`replacement_run_id=47752309957` and
`AUTHORIZE-GENIE-QA-DISPOSABLE-NEGATIVE-HTTP-WITH-HELD-PARSER`. The workflow
validates the earlier deployment against the unchanged source closure and
matches the live bundle. The final smoke requires that new negative pass.

The unedited Core #495 attestation binds the new main SHA, final UUID, passing
negative run, and existing fixture IDs and manifest. In addition to the usual
exclusive window, merge freeze, synthetic-only, Gemini-only and retention
lines, require `QA-GENIE-V12-FINAL-SIX-SLOT-APPROVED`,
`deployment_run=47752309957`,
`bundle_sha256=9f763fdcd26506534211c7be6b09940a67a63531ceb883006091c4fdb964e6e1`,
`provider_project=gen-lang-client-0476206640`,
`billing_mode=free-tier-billing-disabled` and `provider_cap_inr=0`. Verify
the free-tier credential and billing state before attesting. The dispatch
authorization name is retained from the existing smoke workflow.

The protected QA connection stages the schema, RPC branch, and single seed in
one serializable transaction. The seed is bound to the reviewed fixture hashes,
two synthetic identities and a bounded expiry. The service role can consume
one unused slot at a time. The existing diagnostic branch and all three spent
ledgers remain intact. Certification requires the six exact fixture results,
mask 63, replay denial, zero temporary identities and reservation rows, and
unchanged protected fingerprints. The empty final-smoke table prevents another
seed. If recovery is needed, use the original UUID and an independently
approved cleanup dispatch after expiry. It revokes only the original run's
access and removes only its row and synthetic identities.

## Held v19 five-slot release smoke

On merged Core main, run `genie-qa-negative-http.yml` with the exact current
`expected_head_sha`, authorization `AUTHORIZE-GENIE-QA-DISPOSABLE-NEGATIVE-HTTP-WITH-HELD-PARSER`,
and `replacement_run_id=47817615114`. This verifies the historical deployment
evidence against the current source closure and the live held v19 inventory.
Require `FULL_NEGATIVE_GATE_PASS` before authorizing smoke.

Dispatch `genie-qa-parser-smoke.yml` on the same main SHA using
`AUTHORIZE-GENIE-QA-FIVE-SLOT-SMOKE`,
`run_id=0e6a8350-3304-40fd-bda6-3fbe50a37725`, the passing same-main
`negative_run_id`, `replacement_run_id=47817615114`, and the unedited
independent review on Core #495. Leave both revocation record inputs blank.
Use `QA-GENIE-FIVE-SLOT-SMOKE-APPROVED` in place of the six-slot marker,
include the deployment run and bundle SHA-256
`c218b9fd075252e03835093e87ec0830de0a3ab7c5e2f8b6f4a9e9581bec107a`,
and retain the existing exclusive window, freeze, fixture and free-tier
provider fields.

The positive slots are both text buyers, PNG, PDF and XLSX. WAV is excluded
from this release gate. The reviewed fixture manifest and strict assertions
for the retained probes still apply. Require mask 47, zero temporary budget
rows, and baseline preservation. For cleanup-only recovery use the same
reservation UUID and the documented cleanup inputs, with negative and
replacement run IDs blank.
