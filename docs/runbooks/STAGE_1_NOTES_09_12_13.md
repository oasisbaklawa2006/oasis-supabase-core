# Stage 1 — notes for tasks 09 / 12 / 13

**Basis:** Core `main` `25b6889`, Production ledger 559 rows / max `20261218050758` / pending `20261219193000` only. Documentation only; no deployment is authorized.

## `DISPATCH_UOM_UNRESOLVED` — treat as non-existent
- The token does not occur in Core (`supabase/`, `docs/`, `scripts/`), Central, Buyer, Studio or Trace at the time of the audit. There is no function, error code or test to target.
- Core has **no UOM authority table or enum** (no `*uom*` table in `public`). UOM is free text. Production values read-only: `products.uom` = `kg`, `Kg`, `KG`, `Pack`, `pcs`, `Piece`; `products.primary_uom` = `box`, `kg`.
- Dispatch UOM columns: `b2b_dispatch_consignment_lines.uom`, `b2b_dispatch_carton_items.uom`, `b2b_dispatch_handoff_lines.uom`, `b2b_dispatch_events.uom`, `b2b_dispatch_cartons.weight_uom`.
- Related existing WhatsApp-line codes (not dispatch): `unresolved_unit`, `invalid_or_ambiguous_uom`.
- **Rule for 09/12/13:** use the lowercase Core codes already in the data (`kg`, `pcs`, `box`, `pack`) and normalise case at the boundary; do not invent a `DISPATCH_UOM_UNRESOLVED` code. If a canonical UOM list is wanted, that is a new Core item (owner spec first), not a rename of an existing one.

## Genie `ai-order-parse` `.xls` MIME parity — complete
- Core `supabase/functions/_shared/genieOrderParse.ts` accepts `.xlsx` through bounded text extraction and rejects legacy binary `.xls` (`application/vnd.ms-excel` in document mode is rejected; asserted in `genieOrderParse.test.ts`).
- Buyer `src/lib/genie-document-format.ts` mirrors this: `.xls` is classified `xls` and refused client-side; a file named `.csv` that Android labels `application/vnd.ms-excel` is routed through text mode (`genie-intake.ts`, `mode: "text"`), so no `application/vnd.ms-excel` document ever reaches Core.
- No change required. Re-open only if Core starts accepting binary `.xls`.

## `database.types.ts` regeneration for Central
Run from the Central repository root with a Supabase access token that can read project `tcxvcatsqqertcnycuop` (read-only; this introspects, it does not write):

```bash
supabase gen types typescript --project-id tcxvcatsqqertcnycuop --schema public > src/integrations/supabase/database.types.ts
```

Readiness: Production already matches Core `main` except the one pending RLS-only migration (`20261219193000`), which changes no function signatures, so the generated types will be stable across that apply. After regenerating, remove the temporary hand-typed RPC boundaries in Central (`src/lib/rgsGovernedRpc.ts`, `dispatchGovernedRpc.ts`, `threePgsOrderItemRpc.ts`, `threePgsProcurementRpc.ts`, `pnaAssemblyRpc.ts` and the typed-boundary comments in `src/components/phh/*`, `RgsDayClose.tsx`, `RgsReports.tsx`, `ThreePgsProcurementQueue.tsx`) in a Central-owned PR; Core does not edit Central.
