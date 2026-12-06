# Core #495 — one-case audio diagnostic contract for independent acceptance

Status: **proposed contract; source implementation only after independent
acceptance**. This document performs and authorizes no provider request, live
QA mutation, deployment, ledger reset, production action or certification.
The owner selected an owner-encrypted artifact with maximum 24-hour retention
in this chat. All remaining terms below form one concrete review decision.

## Purpose and evidence

Recover the validated extraction from exactly one reproduction of the approved
synthetic WAV. Determine how the model changed product wording before choosing
an audio repair. The owner heard and transcribed `synthetic genie cashew 9
kilograms`; the failed diagnostic isolated product mismatch, while quantity,
unit and count matched. No existing returned name was retained locally.

Source baseline: Core main `47b30b076e89d9bca767045d29d436d0f43e1d4b` after
independently reviewed PR #661. The eventual execution must bind the actual
reviewed implementation's merged main SHA, not silently reuse this baseline.

| Fixed input or prior evidence | Binding |
| --- | --- |
| Fixture run / artifact | `47368799420` / `15857093375` |
| Manifest SHA256 | `ab93b082de284bcb73b1b604eb7413bce5aa0ca89fa852b4f8d057c4e836773e` |
| WAV SHA256 | `3c747d305da3859663f5f71c77113b20b8bba8dcbc7eeb45b6fb7661e84d92bc` |
| Canonical parser WAV request SHA256 | `6c2444ff8e12c5b3bb9a2788b0f6f4821660f6cad57571ef946e8a06ee7b0567` |
| Prior failed follow-up | `47565221196` |
| Original retained row SHA, mask31 | `509b5a5bc53ba7179e55b6e989ffff6340462209f5fb0b6cdea349ac9d14d8bc` |
| Follow-up retained row SHA, mask31 | `b247f51aab6a0795921d59c296881e6e9fc1384e394584bd628f331c5f8a266f` |
| Protected 17-table SHA256 | `5a0094bb85895a2f1f510b9adbc99fa152ccf0cb887f5e46790ddff194c662f5` |
| Held approved credential tag | `acb98f3a2a2d47118dda32fd48ed1a2ad835e73b981891f1c574bb22b6652469` |

## Strict request and spend limits

1. At most **one parser WAV invocation**, permanently consumed before its
   first provider attempt. The existing exact source/provider request shape
   must be used, with no added expected product/transcript hint. No text, PNG,
   PDF, XLSX, replay, batch or full six-slot run is included.
2. The existing adapter allows at most **three upstream attempts** for that
   invocation. This is the total ceiling, including transient retries. No
   transport retry, workflow rerun, refunded slot, recovery reactivation or
   further diagnostic invocation is authorized by this contract.
3. Gemini only, exact approved synthetic evidence only, maximum **INR100 total**.
   Before execution the independent reviewer must establish the actual held
   credential's provider-project binding and an enforceable cost ceiling.
   A spend alert or unsupported assertion is insufficient. A verified free-tier
   project with billing disabled may establish a zero-charge ceiling; that
   fact is not established for the protected QA key by the current UI evidence.
   If the binding/cap cannot be proved, execution remains blocked.
4. The current four parser/function identities, code hashes and JWT flags
   remain pinned. The parser/provider prompt, model and adapter behavior are
   unchanged for the diagnostic. Any required source change is a new reviewed
   change, not a hidden adjustment to this reproduction.

## Separate one-case authority; both spent windows stay immutable

Implementation may propose a separately reviewed, QA-only private one-case
reservation and a narrowly gated extension to the existing reservation RPC.
It must use the existing eligible-buyer parser path, not bypass the parser by
making a standalone provider call with a copied key.

The new authority must admit only the fixed request SHA above, one independently
reviewed fresh diagnostic run identity, one verified disposable eligible buyer
in the existing approved QA company, and a bounded expiry. It must enforce
one atomic reservation under concurrency and retain its spent evidence forever.
No new run UUID or schema is established by this document; the implementation's
source-fixed identity, exact SQL and before/after catalogs need independent
source review before live apply.

The original run and sole follow-up remain in place at their exact hashes and
mask31. Neither row, unused XLSX bit nor old approval becomes reusable. Require
both prior windows expired and temporary access absent before activating a
diagnostic. The extension must not permit a third full certification window,
other request digests, other principals/companies, an extra grant, or later
insertion/reset/deletion/truncation of spent evidence.

## Owner-only result custody, selected in this chat

- Validate the successful synthetic response in memory using the existing
  strict line schema. Retain only validated product/quantity/unit fields,
  source/request/run bindings and mismatch metadata, at most 16KiB. Never
  persist the unrelated provider body, credentials, headers or sessions.
- Encrypt on the runner before any file or artifact write: authenticated
  AES-256-GCM with a fresh data key wrapped to an owner RSA-OAEP-SHA256 public
  key of at least 3072 bits. The private key stays only on the owner's computer;
  it must never enter Git, GitHub secrets, the runner or Supabase.
- The independently reviewed public-key fingerprint is bound in the execution
  approval. No caller-chosen replacement key. The implementation review must
  include successful owner-side decryption of a harmless test payload first.
- GitHub may retain only ciphertext and nonsensitive bounded metadata, with
  one-day retention and observed artifact expiry no later than 24 hours after
  upload. If that access/retention control cannot be enforced, do not call the
  provider. Document the host service's physical-purge/back-up limits honestly;
  do not claim guaranteed physical erasure of third-party backups.
- The owner reviews decrypted content locally without creating a persistent
  plaintext file. Any explicitly saved decrypted copy must be deleted by the
  same 24-hour deadline. No plaintext product text in logs, PR/issue comments,
  ordinary CI artifacts, source, or main. No new provider logging or data sharing.
- Encryption, validation or capture failure never permits a repeat request.
  Preserve redacted failure and spent-state evidence, then reconcile cleanup.

## Required source and execution gates

**Acceptance of this contract authorizes preparing source, tests and a reviewable
PR only.** It does not authorize execution. Independent source approval and
owner merge remain mandatory. The implementation must provide:

1. Read-only protected main-only preflight, no provider calls or live mutations;
   exact QA project `skhpmltfjgqitntkmclb`, verified direct TLS, expected catalogs,
   both retained row hashes, protected fingerprints, held credential inventory,
   exact function identity/source/JWT/version closure and recipient key binding.
2. Offline tests plus real disposable PostgreSQL tests for atomic one-case
   exhaustion, old-window immutability, role/RLS/grant denials, wrong request/
   principal/company/run denial and unknown/partial-state rejection. Meaningful
   crypto tests must cover owner decryption and altered/wrong-key rejection.
3. A fresh independent Core #495 execution approval from
   `dineshmutrejabackup-cmd`, bound to actual merged main, immutable successful
   preflight artifact, reviewed SQL/capture source, request digest, new identity,
   recipient fingerprint, exact upstream limit/cap, provider retention review,
   exclusive QA writer window and main freeze. Its expiry is at most one hour
   from posting and must leave the implementation's documented setup/probe/
   cleanup margin. Existing comments do not authorize this diagnostic.
4. A protected manual workflow dispatched by `oasisbaklawa2006`, environment
   `genie-qa-bootstrap`, independently approved by `dineshmutrejabackup-cmd`,
   sharing the existing QA concurrency lock. Durable possible-write intent
   must precede any mutation. A single authorized execution may combine its
   exact reviewed QA authority apply and one-case run; no separate free-standing
   provider route is allowed. Unknown commit/activation outcomes require
   read-only reconciliation before any further action.
5. Bounded provider deadline with reserved cleanup time. Unconditional access
   revocation and deletion/logout of only verified own disposable identities;
   exact held-secret/function readbacks and all 17 protected fingerprints plus
   both old row hashes unchanged. Own temporary-setting version recycles need
   precise evidence; they must not mask source or identity drift.

## Outcome and stop condition

The diagnostic can establish an observed synthetic product extraction mismatch;
it cannot certify Track1, clear XLSX/replay/isolation requirements, accept a new
fixture/alias or authorize further provider testing. Select the actual audio
repair from the recovered result and review its source separately. Any future
certification window needs its own Mission Control contract and approvals.

Track2 WhatsApp production, historical held rows, controllers/provider delivery,
media promotion and Buyer physical-device UAT remain held. No production access
or deployment is granted. Do not implement or dispatch if an independent owner
rejects these limits or any prerequisite remains missing.
