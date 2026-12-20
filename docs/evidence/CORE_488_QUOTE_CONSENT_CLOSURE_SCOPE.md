# Core #488 — Quote-consent bypass closure scope (`submit_customer_order_v1`)

**Issue:** [#488](https://github.com/oasisbaklawa2006/oasis-supabase-core/issues/488) (OPEN P0)  
**Distinct from:** [#232](https://github.com/oasisbaklawa2006/oasis-supabase-core/issues/232) quotation lifecycle / P106 — do not conflate.

## Implemented on `main` (source)

| Artifact | Path |
|----------|------|
| ACL migration | `supabase/migrations/20261101040000_customer_checkout_legacy_submit_quote_consent_barrier_v1.sql` |
| pgTAP | `supabase/tests/20261101040000_customer_checkout_legacy_submit_quote_consent_barrier_v1.sql` |
| Related contract | `supabase/tests/customer_checkout_authoritative_quote_contract.sql` |
| Caller census | `docs/evidence/CORE_488_BUYER_CHECKOUT_QUOTE_CONSENT_CENSUS.md` |

**Design:** `REVOKE EXECUTE` on `submit_customer_order_v1(text,date)` from `PUBLIC`, `anon`, `authenticated`; `GRANT` to `service_role` only. Buyers must use `customer_checkout_quote_v1` + `submit_customer_order_quoted_v1`.

## Stage 1 scope (this reconciliation)

1. **Confirm production ledger** includes `20261101040000` on the deployment target (it predates Indusfood ceiling `20261214074500`; if Phase A max is `20261214074500`, this version should already be applied — verify read-only, do not assume).
2. **Re-run pgTAP** on release SHA (commands in `docs/runbooks/STAGE_1_CORE_RECONCILIATION.md`).
3. **No new migration** unless read-only proves ACL regression or a new caller path (e.g. `GRANT` restored, alternate signature).

## Required work to close #488 (not done in Stage 1 prep)

| Work item | Path / surface |
|-----------|----------------|
| Ephemeral authenticated negative test (direct legacy RPC → denied) | New pgTAP or hosted Buyer preview harness |
| Positive quoted submit (fingerprint + single SO) | Existing checkout contract tests + Buyer E2E |
| Caller census vs **live** clients | Buyer `oasis-baklawa`; Central web checkout ([#664](https://github.com/oasisbaklawa2006/Oasis-Baklawa-Central/issues/664) / #665) |
| Post-deploy read-only ACL | `has_function_privilege('authenticated', 'submit_customer_order_v1(text,date)', 'EXECUTE')` → false |
| Independent security review | Codacy/CodeQL + human owner on any **new** migration (none planned) |
| Handoff evidence | Buyer [#64](https://github.com/oasisbaklawa2006/oasis-baklawa/issues/64), Central #437 |

## Reviewer sign-off blockers

- Production ACL readback after **owner-approved** migration release only.
- Proof that no production `authenticated` client still calls `submit_customer_order_v1` without quote consent (app versions + RPC logs).
- Core #232 quotation lifecycle may remain open; **#488 closes on checkout consent boundary only**.