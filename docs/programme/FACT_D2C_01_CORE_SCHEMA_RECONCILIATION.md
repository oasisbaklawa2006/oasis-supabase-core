# FACT-D2C-01 — Core source/schema reconciliation and implementation gate

**14 Dec 2026 — Indusfood source reconciliation.** This is a read-only source audit. It does not certify deployment or create a factory transaction.

## Verified default-branch schema

Source: `supabase/migrations/20261119200000_retail_orders_identity_payments_v1.sql`.

| Field/table | Verified meaning | Factory consequence |
| --- | --- | --- |
| `retail_orders.id` | UUID retail order identity | Retain; never map to B2B order id |
| `retail_orders.customer_id` | Retail customer identity, separate from B2B company | No B2B account/credit impersonation |
| `retail_orders.quote_id` | Unique quote reference | Preserve commercial version/snapshot |
| `retail_orders.idempotency_key` | Unique per customer | Existing order creation idempotency is **not** factory-intake idempotency |
| `retail_orders.status` | `pending_payment`, `paid`, `cancelled` | No built-in factory-accepted state |
| `retail_orders.snapshot` | JSONB commercial snapshot | Inspect/validate exact SKU, quantities, delivery and gift details before contract mapping; do not guess structure |
| `retail_orders.reservation_expires_at` | Timestamp for a *reservation window* | Does **not** prove physical allocation |
| `retail_orders.stock_reservation_enforced` | CHECK constrained to `false` | Cannot legally set true without reviewed forward-only migration |
| `retail_orders.paid_after_reservation_expiry` | Explicit late-payment indicator | Force revalidation before allocation |
| `retail_payment_intents` | Provider association, amount/currency, captured state | Verify amount and event lineage; do not trust UI paid flag |
| `retail_payment_events` | Append-only, provider-event-id unique, recorded outcomes including mismatch | Only validated applied events can contribute to payment evidence; not sufficient alone for stock |
| `retail_serviceable_pincodes`, `retail_shipping_fee_slabs` | Configuration tables | No invented PIN/rate/dispatch promise |
| `retail_customers`, `retail_sessions` | Phone-verified retail identity | Customer and recipient PII role separation |

**Existing retail checkout source**: `supabase/functions/_shared/retailCheckout.ts`, `supabase/functions/retail-checkout`, and `supabase/functions/razorpay-webhook`. Existing tests: `supabase/tests/retail_orders_identity_payments_v1.test.sql` and `scripts/uat/retail-checkout-local-sandbox-e2e.ts`. Reuse them.

## Confirmed missing *contract*, not necessarily a production incident

1. No proven Core factory intake receipt / status attached to `retail_orders` in the inspected migration.
2. No physical inventory allocation enforced by that migration. An expiry timestamp is not a claim.
3. No authoritative `order_version` field in `retail_orders`; factory contract must define a durable version/fingerprint from immutable accepted snapshot or a governed version table.
4. No confirmed retail parcel dispatch and gate custody contract in the inspected retail migration.
5. Core #561 and #562 are independently verified merged, with merge SHAs `98d2469993575bb61a691bb73bc3fbb816faea49` and `5da9a432ac0644587c104e517091e2e5607c5cce` respectively; both are ancestors of Core main `bb8d56364e27de9863e6e8203154559f40da444a`. This certifies source ancestry only, not deployment or activation. The canonical retail migration still constrains `stock_reservation_enforced=false`. No `retail_factory_intake_request_v1` implementation was found in the indexed default-branch source; an authoritative inventory/custody mapping remains required.

## Canonical lot-allocation mapping — source reconciliation on 14 December

| Existing Core authority | Verified constraints | FACT-D2C-01 disposition |
| --- | --- | --- |
| `reserve_rgs_stock` (20260907144001) | Authenticated inventory manager/receiver; store mutation scope; product/SKU/location advisory lock and stock balance row lock; explicit correlation; partial/pending reservation possible. Demand types b2b, pna, outlet, internal only; b2b requires order_id, non-b2b forbids it. | Reuse transactional stock kernel only behind a future reviewed retail intake contract. Neither a retail customer UUID nor an arbitrary internal demand reference is a retail allocation authority. |
| `allocate_lots_to_reservation` (20260907144001) | Staff/store scope, reservation row lock, allowed reservation state, positive quantity bounded by unallocated reserved amount, FEFO/FIFO, product/SKU/location advisory lock and lot-position row locks. Insufficient lots raises and rolls back the statement. | Durable lot allocations are the evidence; do not treat aggregate reservation or paid state as allocation. Atomic reservation + lot allocation must be designed as one transaction; correlation replay must bind operation, retail version, line and quantities, not merely reuse a key. |
| `enforce_rgs_factory_line_reference_v1` / `bind_factory_production_job_line_v1` (20261120235600) | B2B order_item_id foreign key to public.order_items, matching order/product/quantity, current finance clearance for governed production orders, exact production-job lineage. Non-B2B demand cannot set that line ID. | Never create a fake B2B order/order_item, bypass finance clearance, or attach a retail UUID to a B2B FK. A separate reviewed typed retail-line lineage adapter is required, sharing the stock kernel and movements, not a second inventory ledger. |
| `release_rgs_reservation`, `pick_rgs_reservation`, `issue_rgs_stock` (20260907144001) | Reservation row locks, product/SKU/location locks and existing custody/balance semantics. | A future retail claim/release/pick adapter must preserve these semantics, including QC, expiry, cancellation, shortage and exactly-once release. |
| `reserve_3pgs_requirement_stock` / `issue_3pgs_requirement_stock` (20260820100000); `create_assembly_job` / `reserve_assembly_components` (20260819120000) | Existing governed requirement/job identity, staff authority, component locks and store custody. | Reuse only after an explicit reviewed retail-to-job/requirement mapping. No direct browser allocation or invented assembly demand. |

A canonical typed retail reservation-to-line bridge was not found in the indexed migration source. The existing order snapshot and quote must first yield a stable line identity/version, then a reviewed Core-only principal and atomic adapter must bind retail intake to canonical reservation/allocation rows. Current source constrains retail stock_reservation_enforced=false; no runtime writer is authorized here. The proposed design checkpoint may be reviewed independently of the future implementation, but does not clear Gate 2. Required future tests: same-key different-payload conflict, stale retail version, mismatched lot/reservation, concurrency for final stock, rollback of partial allocation, unauthorized customer/staff/store, QC/expiry, release replay, B2B Finance/line preservation. No live DB, grant or deployment certification.

## Required minimum Core implementation, in safe order

**Gate 1 — read projection (nonmutating):** Design a service-authorized, fail-closed readiness query from the existing retail order and verified payment evidence. Return `HOLD` when payment, shipping/serviceability, source snapshot, reservation or policy evidence is missing. It must never return `STOCK_ALLOCATED` merely because `status='paid'`.

**Gate 2 — inventory authority:** Candidate source references for the next bounded review: `20260907143000_macro_inventory_lot_position_runtime.sql`, `20260907144001_macro_inventory_factory_runtime_authority_wiring.sql`, `20260820100000_3pgs_governed_fulfilment_authority.sql`, `20260819120000_pna_assembly_job_governed_authority.sql`, and `20261120235600_factory_rgs_order_line_trace_authority.sql`. These establish existing source surfaces, not proof that a retail principal can reserve a lot or that a B2B writer is safe to reuse. The source mapping above identifies the reusable transaction kernel and the missing typed retail-line bridge. A separately reviewed forward-only adapter and role contract are prerequisites to implementation.

**Gate 3 — durable exactly-once intake:** Append-only event/receipt with unique `(retail_order_id, version, operation)`, replays returning original result. No P&A job creation until real stock or governed shortage proof exists.

**Gate 4 — existing factory routing:** Central Order Pool reads a Core projection; P&A and RGS/3PGS continue using existing authorities; retail parcel/gate contracts reviewed separately. No B2B dispatch mutations reused by assumption.

**Gate 5 — hosted UAT and physical certification:** Real provider sandbox, printer/scanner/gate acceptance, payment exceptions and B2B golden-order regressions.

## Non-negotiable regression cases

- Forged `paid` browser flag, mismatched Razorpay amount, late paid event: HOLD.
- Two simultaneous prepaid retail orders for the last available lot: at most one valid allocation.
- Same event replay / two workers: one receipt and one downstream job.
- Cancelled/changed retail order: no stale job; allocated stock reconciled.
- Missing serviceable PIN/rate/SLA: no fabricated shipping promise.
- COD: HOLD until explicit owner-approved policy.
- B2B existing order-to-gate: unchanged.
- Cross-customer or B2B principal: no retail PII leakage or mutation.

**Release posture:** NO-GO. This file is a schema-derived checkpoint, not an implementation of Gates 1–5. No migrations or functions changed.
