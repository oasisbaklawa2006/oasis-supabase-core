# WA-05 / WA-01 governed read projections

Base: 7115f56632d952655f946f2a035b12d2aaff31a2. Additive migration only; no live environment changes, no mutation grants, no rollout changes.

## WA-05

`list_final_invoice_credit_terms_v1(p_company_id, p_final_invoice_id?, p_proposal_id?, p_after_proposal_id?, p_limit=50)` uses existing AAL2 Finance staff authority (FINANCE_HEAD, FINANCE_EXEC, OWNER, ADMIN, SUPER_ADMIN), active staff checks, and exact company/invoice binding. These roles have internal company-selection authority consistent with existing Finance read RPCs; this is not a buyer company-membership API. No raw ledger access. Returns canonical invoice number, commercial version, proposal version and days, maker/checker UUIDs, timestamps, reason and evidence references. Approval state reports the actual immutable approval record; `is_current` separately requires issued invoice, matching commercial version and latest proposal. Neither implies mutation permission. A checker UI must require pending + current, independent actor, management role, and fresh readback; both writers remain revoked. Exact proposal ID lookup supports readback. Stable UUID keyset order; limit 1–100; use last returned proposal ID for next page. No request keys or bank details are returned.

## WA-01

`list_my_ops_triage_items_v1(p_after_item_id?, p_limit=50)` returns only active internal staff's own unresolved producer rows, including hard stops. No cross-owner admin override, no fake identities, no direct reads/writes. Pair with existing `list_my_ops_triage_snoozes_v1`; hard stops cannot be snoozed. This does not populate the producer ledger, invent domain/severity descriptions, or wire Central. An empty result is not proof that all operational domains are clear.

## Validation

39 pgTAP assertions include role/privilege checks, real disposable fixture readback, cross-company filter and actor isolation, AAL1 and active non-Finance denial, stale/approved/current distinctions, pagination, unchanged mutation grants and default-off credit rollout. Test fixtures use transaction rollback and do not use any linked environment. Local CLI/DB unavailable; required clean database replay and pgTAP in hosted PR CI. No merge until independently reviewed.
