import type { SupabaseClient } from "npm:@supabase/supabase-js@2.95.0";
import type { RuntimeCatalog, RuntimeCatalogAlias, RuntimeCatalogProduct } from "./runtime/types.ts";

const PAGE_SIZE = 1000;

/** One row of either table; each select returns a subset of these columns. */
type CatalogRow = {
  id: string;
  sku: string;
  name: string | null;
  product_name: string | null;
  short_name: string | null;
  category: string | null;
  subcategory: string | null;
  packaging_code: string | null;
  is_active: boolean | null;
  created_at: string | null;
  product_id: string;
  alias_text: string | null;
  canonical_name: string | null;
};

/** Reads every page: one request is silently capped at the project row limit. */
async function selectAll(admin: SupabaseClient, table: string, columns: string) {
  try {
    const rows: CatalogRow[] = [];
    for (;;) {
      const { data, error } = await admin
        .from(table)
        .select(columns)
        .order("id")
        .range(rows.length, rows.length + PAGE_SIZE - 1);
      if (error) throw error;
      if (!data?.length) return rows;
      rows.push(...(data as unknown as CatalogRow[]));
    }
  } catch (cause) {
    throw new Error(`catalog read failed: ${table}`, { cause });
  }
}

function canonicalFromRow(row: CatalogRow, fallback: string): string {
  const c = row.canonical_name;
  return (typeof c === "string" && c.trim()) || fallback;
}

/** Bulk catalogue loader for edge webhook resolver (read-only). */
export async function loadCatalogForEdge(admin: SupabaseClient): Promise<RuntimeCatalog> {
  const products = await selectAll(
    admin,
    "products",
    "id, sku, name, product_name, short_name, category, subcategory, packaging_code, is_active, created_at",
  );

  const mappedProducts: RuntimeCatalogProduct[] = products.map((p) => ({
    id: p.id,
    sku: p.sku,
    name: p.name ?? p.product_name ?? "Unnamed product",
    product_name: p.product_name ?? null,
    short_name: p.short_name ?? null,
    category: p.category ?? null,
    subcategory: p.subcategory ?? null,
    packaging_code: p.packaging_code ?? null,
    is_active: p.is_active ?? null,
    archived_at: null,
    created_at: p.created_at ?? null,
    updated_at: null,
  }));

  const aliasRows = await selectAll(admin, "product_aliases", "id, product_id, alias_text, canonical_name");

  const aliases: RuntimeCatalogAlias[] = [];
  for (const row of aliasRows) {
    const product = mappedProducts.find((p) => p.id === row.product_id);
    if (!product) continue;
    const alias_text = String(row.alias_text ?? "").trim();
    if (!alias_text) continue;
    aliases.push({
      alias_text,
      canonical_name: canonicalFromRow(row, product.name),
      product_id: row.product_id,
      alias_type: null,
    });
  }

  return { products: mappedProducts, aliases };
}
