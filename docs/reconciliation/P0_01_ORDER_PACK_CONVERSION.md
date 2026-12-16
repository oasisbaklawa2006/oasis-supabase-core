# P0-01 order pack conversion

The commercial line quantity and UOM remain on the order and invoice. For a typed B2B line, the RGS RPC accepts commercial quantity, resolves the line's frozen `pack_size` UOM and snapshots the conversion on the reservation. RGS quantities for confirmed conversions are whole primary packs. The manufacturing requirement is packs times `kg_per_primary_pack`. The rounding variance is that requirement less the commercial quantity expressed in kg. A shortage job receives the uncovered pack count times the snapshotted pack weight.

Missing pack weight or an unresolvable UOM blocks new governed B2B allocations with `SKU_CONVERSION_INCOMPLETE`. Historical `LEGACY_ERP` rows without conversion data retain their previous quantity behavior and carry `LEGACY_UNCONFIGURED` on new reservations. Existing reservations are not rewritten. Central blocks unconfirmed conversions and directs staff to Product Master. Non-B2B reservation sources retain their existing quantity contract.

The read-only staff preview uses the same Core resolver as the mutation. The mutation revalidates the line and the trigger verifies the conversion snapshot. The original correlation replay checks and active-staff gates remain in force. Standard B2B prices use the approved listed price without applying the company discount a second time.

Before release, verify physical net kg per primary pack and the commercial UOM for each published SKU. Do not infer pack weight from grams per piece or a SKU name. Reconcile stock balances to whole primary-pack units for the affected products and review open reservations before enabling the new flow. Apply the reviewed Core migration through the governed release process, then release Central. The migration contains no product-data backfill.
