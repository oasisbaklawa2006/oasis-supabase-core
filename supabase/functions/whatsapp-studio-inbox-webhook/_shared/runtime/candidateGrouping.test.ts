import { collapseCandidatesByLogicalGroup } from "./candidateGrouping.ts";
import type { RuntimeCatalogProduct } from "./types.ts";

const makeProduct = (id: string, sku: string, name: string, created_at: string): RuntimeCatalogProduct => ({
  id, sku, name, product_name: name, short_name: null, category: null,
  subcategory: null, is_active: true, created_at,
});
const older = makeProduct("older", "OAS-AS-BKL-0001", "Chocolate Cashew Tart", "2025-01-01");
const newer = makeProduct("newer", "OAS-AS-BKL-0002", "Cashew Tart", "2026-01-01");
const candidate = (p: RuntimeCatalogProduct, confidence: number, matched_term: string) => ({
  product_id: p.id, sku: p.sku, product_name: p.name, matched_term,
  match_source: "alias", confidence,
});
const catalog = { products: [older, newer], aliases: [] };
function winner(a: number, b: number, termA: string, termB: string): string {
  const { collapsed } = collapseCandidatesByLogicalGroup(
    [candidate(older, a, termA), candidate(newer, b, termB)], catalog, "chocolate cashew tart",
  );
  if (collapsed.length !== 1) throw new Error("Expected one logical family");
  return collapsed[0].product_id;
}
Deno.test("stronger family match wins over row age and SKU serial", () => {
  if (winner(0.97, 0.80, "chocolate cashew tart", "cashew tart") !== "older") throw new Error("Stronger match lost");
});
Deno.test("exact alias wins equal-confidence family matches", () => {
  if (winner(0.95, 0.95, "chocolate cashew tart", "cashew tart") !== "older") throw new Error("Exact alias lost");
});
Deno.test("equal matches retain newest-row tie break", () => {
  if (winner(0.95, 0.95, "chocolate cashew tart", "chocolate cashew tart") !== "newer") throw new Error("Newest row lost");
});
