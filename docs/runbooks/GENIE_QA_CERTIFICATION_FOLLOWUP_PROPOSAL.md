# Genie QA certification after the first spent window

Status: **source repair and authority proposal for independent review**, Core
#495. This document is not an executable authorization or a schema contract
already accepted by Mission Control. No hosted write, new paid request,
ledger reset, new activation or third attempt is authorized by this proposal.

## Established evidence and unresolved result

On frozen Core main `8f6155d873f795c7dade42c65089659cb008a531`, negative run
47552809144 passed the complete held-parser gate and all 17 protected table
fingerprints. Paid smoke 47553563320 then passed its preparation, real
two-company cart isolation, seven denial checks, both text requests, PNG and
PDF. WAV returned valid HTTP 200/ok/line shape, but its line values did not
match the strict oracle. The response values were deliberately not retained.
There is no evidence identifying which field differed. XLSX and consumed-slot
replay were not reached and remain uncertified.

The reviewed fixture artifact 15857093375 was produced by fixture run
47368799420 at source `a436b60062f4dc15ac7b105e8043f38c95b6576d`.
`build_parser_smoke_fixtures.py` generates WAV using espeak en-in, speed 135,
with the exact spoken string `Synthetic Genie Cashew nine kilograms`.
The WAV SHA-256 is
`3c747d305da3859663f5f71c77113b20b8bba8dcbc7eeb45b6fb7661e84d92bc`.
It is mono, 22,050 Hz, 16-bit PCM, approximately 3.307 seconds long.
This establishes intended synthetic speech, not the model's actual extraction.

The parser contract requires explicit positive quantities and preserved
product wording. It does not mandate that spoken `kilograms` be abbreviated
as `kg`. The source repair therefore treats only `kg`, `kilogram` and
`kilograms` as equivalent in the smoke oracle. It does not change production
parser output, quantities, names, catalogue matching, request bytes, fixtures
or their approved digests. There is no fuzzy matching, unit conversion or
retroactive PASS for the failed run. A changed product or quantity still fails.

For a future authorized synthetic run, mismatches report only fixed field
labels (product, quantity, unit, count or association) and bounded line counts.
No actual returned values, response bodies, buyer text, media, credentials or
provider proof are printed or retained. Only the fixed synthetic case labels
may emit those diagnostics. Raw result capture and provider-console logging
remain outside this repair.

## Existing authority remains a hard stop

The committed singleton row is retained unchanged:

- run UUID `602d0f91-66c8-412f-8518-3bd3edf47694`;
- issued `2026-12-05T18:26:55.562811Z`, expiry `2026-12-05T18:49:53Z`;
- reservation mask 31: text A/B, PNG, PDF and WAV consumed; XLSX unused.

The finalizer revoked the two temporary settings, removed its identities,
verified the original held secret inventory and all 17 table fingerprints,
then reported `QA_SMOKE_PROBE_NOT_CERTIFIED`. Independent database readback
confirmed 3 original Auth users, 1 original session, no temporary users and
the retained row. The protected fingerprint remains
`5a0094bb85895a2f1f510b9adbc99fa152ccf0cb887f5e46790ddff194c662f5`.
All four function identities/hashes/JWT flags are unchanged. Their counters
advanced by exactly two: gateway16 / OTP24 / bridge22 / parser6.

The current schema permits one row only; the current smoke preflight requires
an empty ledger. Thus a new UUID, later expiry, new pin or this oracle repair
cannot authorize another run. Never delete, replace, reset, refund or reuse the
row, or send a direct provider request outside the protected workflow.
Do not repin parser6 or reinterpret the unused XLSX bit as a fresh six-slot run.

## Proposed bounded subsequent-attempt contract

Mission Control and an independent owner must accept a concrete subsequent-
attempt contract before implementation of a privileged retry route. The
following is the proposed minimum; it is not permission to apply DDL:

1. Preserve the entire legacy row and its exact fingerprint permanently in
   place. Enforce an immutable history boundary and retain original artifacts
   15946897250 (lifecycle), 15946961854 (intent) and 15947011901 (revocation).
2. Allow at most **one additional**, independently authorized six-slot window,
   with a new UUID and separately recorded provider allowance. The old mask and
   six slots never become reusable. No third window, implicit quota increase,
   refund, retry loop, overlapping window or caller-selected table/schema.
3. Add separate append-only attempt authority rather than recycling the old
   singleton. Its new immutable identity binds the old attempt, reviewed source,
   exact fixture/request digests, approved companies and disposable principals,
   expiry and independent review. Only monotonic one-use reservations can change.
4. Implement the extension only through a new independently reviewed Core QA
   contract and protected main-only preflight/apply workflow. Pin isolated
   project `skhpmltfjgqitntkmclb`, direct TLS connection, existing exact schema,
   RPC bodies/owners/ACLs/RLS, the old row and all 17 protected fingerprints.
   Preflight is read-only. Apply needs fresh exclusive-writer attestation and
   immutable successful preflight evidence; unknown/partial state stops.
5. Preserve six-slot concurrency/exhaustion, per-request three-attempt limits,
   company/media isolation, least-privilege transport, revocation and
   unconditional identity cleanup. Require local PostgreSQL concurrency and
   role tests proving history cannot change, the old run cannot reserve,
   overlap/duplicate approvals fail and an extra attempt cannot be inserted.
6. Independently reconcile held metadata and code/source closures before
   approving new pins. Recertify negative HTTP on the actual merged main, then
   obtain a new provider/fixture/writer approval and environment approval for
   the additional allowance. Earlier run IDs, windows and permissions do not
   transfer automatically. No new credentials are requested by this proposal.
7. Certify only after six actual positives, required denials, cross-buyer and
   consumed-slot replay checks, exact final reservation state, complete cleanup
   and independently verified preservation. Keep separate provider-failure and
   operational acceptance gates explicit; injected offline tests cannot be
   reported as real provider behavior. A further ambiguous or failing attempt
   remains NO-GO and cannot mint another window.

Until that contract and its protected implementation are independently accepted,
Track 1 is **BLOCKED**, even if the oracle repair is merged. Track 2 WhatsApp
production, job10, the 87 historical rows, queued production work, Buyer build/
device UAT, AI-copy v46, OPENAI_API_KEY and media-promotion holds remain in force.
