# Protected single-follow-up certification route — source candidate

This implements the bounded contract in
[the follow-up proposal](GENIE_QA_CERTIFICATION_FOLLOWUP_PROPOSAL.md).
Reviewing or merging this source does not apply SQL, authorize a paid run,
certify Track 1, release WhatsApp production, or clear Buyer device UAT.
Core #495 remains the acceptance authority. No third attempt is implemented.

## Evidence and immutable limits

The original attempt remains in `genie_qa_parser_budget.run_window`:

- run `602d0f91-66c8-412f-8518-3bd3edf47694`, expired, mask 31;
- SHA-256 of PostgreSQL `to_jsonb(row)::text` plus LF:
  `509b5a5bc53ba7179e55b6e989ffff6340462209f5fb0b6cdea349ac9d14d8bc`;
- paid workflow 47553563320 failed its WAV value oracle; XLSX and consumed-slot
  replay were not reached. Cleanup succeeded. There is no retrospective PASS.

The extension adds only `genie_qa_parser_budget.followup_window`, one singleton
row maximum, with source-fixed UUID `c5c119ed-6986-4ce9-965d-a664a3a23c99`.
Its old row prerequisite must be expired with the exact original history hash.
The two approved companies are fixed. Principals, fixture request hashes and
expiry are immutable once inserted. Expiry is at most one hour from issue.
Only one newly consumed bit may change per reservation, up to mask 63. Neither
table permits deletion, truncation, reset, refund, replacement or a third row
through this authority. Legacy reservations are disabled after the extension.

The public RPC signature stays unchanged, remains security invoker with an
empty search path and `service_role` only. The service role has no INSERT,
DELETE, TRUNCATE or expiry update grant. Anonymous and authenticated roles
cannot read the private authority. No Edge deployment or canonical migration
is part of this change. The QA migration ledger remains the exact 533 prefix.

## Source and local proof

`parser_followup_upgrade.py` contains the fixed literal SQL and verifies it
against `parser_followup_candidate.sql` before any remote apply. There is no
SQL input, chosen table, SHA override or reset route. Catalog readbacks bind
schema ownership/ACLs, columns, constraints, indexes, triggers, RLS/policies,
RPC body, ownership, security mode, configuration and role grants.

Catalog hashes include a final LF. PostgreSQL 18's duplicate NOT NULL catalog
constraints are excluded; the same property is captured through `attnotnull`.
The starting hash was independently matched against SELECT-only QA readback;
the resulting hash is derived from actual disposable local PostgreSQL DDL:

| State | SHA-256 |
| --- | --- |
| Starting authority | `c46ee3b2ea8c120d0eb7683b5a0fceb5c0cd889e149a73b0663d8a9641065b8a` |
| Empty follow-up authority | `e7fcc6e056918c186b77a6ca73dd0d7fb28f10afd4779baef7300641aa22b155` |

The CI database proof installs PostgreSQL 17 to match hosted QA. PostgreSQL
16 reports a different deparsed catalog and is not an accepted apply baseline.

The local proof tests actual role denials, immutable original history, second
row denial, one-slot concurrency, old-run denial, cross-buyer media denial,
replay denial and complete six-slot consumption. Deliberately changed RLS,
triggers or grants fail the catalog check. Offline unit tests cover approvals,
expiry, exact artifact comparison, source/target bindings, transactional
rollback, read-only preflight isolation and credential-free transport. Parsed
workflow tests reject bypass conditions, extra commands and failure suppression.

## Protected rollout — each stage must be observed

1. Obtain independent human source approval and green required checks, then
   have the owner squash merge and re-establish the main freeze. Agents do not
   approve or merge. Every later `release_sha` is that actual current main,
   never the candidate branch SHA or an earlier main.
2. Independently reconcile held function identities, hashes and JWT flags.
   The candidate starts at gateway16 / OTP24 / bridge22 / parser6, reflecting
   exactly the previous smoke's temporary-secret POST and DELETE. Only after
   review of that reconciliation may the owner authorize the protected
   `GENIE_QA_APPROVED_PARSER_BUNDLE` value from `parser_function_versions.PIN`.
   The source pin alone is not approval to change the environment variable.
3. Dispatch **Genie QA single follow-up authority (protected manual)** on main
   with `release_sha` and `apply=false`. All other inputs must be empty. The
   protected QA environment still requires its independent human reviewer.
   This path uses read-only connections and performs no DDL, Auth writes,
   access activation or provider call. Inspect the successful workflow and
   immutable `genie-qa-followup-preflight-<sha>-<run>` artifact.
4. The independent owner posts a fresh, unedited Core #495 comment binding
   `QA-PARSER-EXCLUSIVE-WINDOW`, `MAIN-MERGE-FREEZE`,
   `QA-PARSER-ONE-FOLLOWUP-AUTHORITY-APPROVED`, `release_sha`, `preflight_run`,
   `preflight_artifact`, `legacy_run`, `legacy_sha256`, `followup_run` and
   `expires_at`. Use the exact values above and the actual artifact IDs. Expiry
   is a real UTC timestamp no more than one hour after comment creation. At
   least 15 minutes must remain immediately before DDL; at least two minutes
   must remain before commit. Duplicate or conflicting bindings are rejected.
5. Dispatch the same workflow with `apply=true`, authorization
   `AUTHORIZE-GENIE-QA-ONE-FOLLOWUP-AUTHORITY`, actual approved preflight run
   and artifact IDs, and that independent comment ID. The workflow validates
   their provenance, requires the current snapshot to equal the exact prior
   artifact, uploads possible-write intent first, then applies only the fixed
   DDL in a serializable transaction through direct QA TLS. It locks the legacy
   row and checks both catalogs, history and all 17 protected table hashes
   before commit. It then repeats held metadata and secret-inventory readback.
   The new table must still be empty. This is not a paid-smoke workflow.
6. Independently reconcile the successful apply artifact and held QA state.
   Dispatch the existing negative HTTP workflow on the same actual main with
   the reviewed parser6 pin. Verify actual success, `FULL_NEGATIVE_GATE_PASS`,
   held authenticated-parser HTTP 401 and unchanged protected fingerprints.
7. Only then obtain a separate fresh paid-smoke comment with the existing
   six-slot fields plus `QA-GENIE-ONE-FOLLOWUP-SMOKE-APPROVED`, `legacy_run`
   and `legacy_sha256`. It must bind the fixed new UUID, actual negative run,
   reviewed fixture artifact/manifest, a separately approved INR100 maximum,
   Gemini only, synthetic only, retention review and exclusive writer window.
   At least 35 minutes must remain when preparation begins. Dispatch the
   existing protected smoke workflow with authorization
   `AUTHORIZE-GENIE-QA-ONE-FOLLOWUP-SMOKE`. Preparation refuses any existing
   follow-up row. This is one window, not a retry loop.
8. Accept only after observing all six strict positive cases, required denials,
   company/media isolation, consumed-slot replay, final mask63, original row
   SHA unchanged, temporary access revocation, disposal of own users/sessions,
   all 17 protected fingerprints, held credential inventory and exact expected
   function version readback. Failed transport still runs finalization and
   cannot emit certification. Core #495 needs independent acceptance evidence.

## Unknown outcomes and failure

Do not rerun a possibly committed apply or paid preparation blindly. Preserve
the possible-write intent and reconcile via SELECT-only catalog/history/table
and held-state readbacks. The before-only upgrade preflight refuses installed
or partial authority. An installed but incompletely evidenced authority needs
independent reconciliation, not an idempotent CREATE, dropped schema or reset.
An inserted follow-up row is permanently spent even if a transport case fails;
there is no recovery route that reopens its allowance.

The existing cleanup-only authorization can remove only its verified expired
run's disposable identities and digest-bound temporary settings. It never
changes either ledger row or certifies transport. Uncertain secret mutation or
unknown cleanup requires reconciliation before further action.

The 17-table fingerprint must remain
`5a0094bb85895a2f1f510b9adbc99fa152ccf0cb887f5e46790ddff194c662f5`.
Track 2 production WhatsApp controllers, cron/provider delivery, the 87 held
historical rows, media promotion and AI-copy remain held. Buyer physical-device
UAT remains a separate owner gate even after a later Track 1 acceptance.
