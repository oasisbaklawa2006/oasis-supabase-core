import type { RuntimeCatalogProduct } from "./types.ts";

export const CASHEW_TART_FAMILY_SKUS = [
  "OAS-AS-BKL-0020",
  "OAS-AS-BKL-CSH-BULK-0003",
  "OAS-AS-BKL-CSH-BULK-0004",
] as const;

const CASHEW_TOKENS = new Set(["cashew", "kaju"]);
const TART_TOKENS = new Set(["tart"]);

function nameTokens(product: RuntimeCatalogProduct): string[] {
  return [product.name, product.product_name, product.short_name]
    .filter(Boolean)
    .join(" ")
    .toLowerCase()
    .replace(/[^a-z0-9\s-]/g, " ")
    .split(/\s+/)
    .map((t) => t.trim())
    .filter(Boolean);
}

export function isCashewTartFamilyProduct(product: RuntimeCatalogProduct): boolean {
  return productFamilyKey(product) === "cashew_tart";
}

export function isCashewTartFamilySku(sku: string | null | undefined): boolean {
  if (!sku) return false;
  return (CASHEW_TART_FAMILY_SKUS as readonly string[]).includes(sku);
}

export function productFamilyKey(product: RuntimeCatalogProduct): string | null {
  const tokens = nameTokens(product);
  const hasCashew = tokens.some((t) => CASHEW_TOKENS.has(t));
  const hasTart = tokens.some((t) => TART_TOKENS.has(t));
  if (hasCashew && hasTart) return "cashew_tart";
  return null;
}

export function isCashewTartFamilyUtterance(text: string): boolean {
  const tokens = text
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9\s-]/g, " ")
    .split(/\s+/)
    .filter(Boolean);
  if (tokens.length < 2) return false;
  const hasCashew = tokens.some((t) => CASHEW_TOKENS.has(t));
  const hasTart = tokens.some((t) => TART_TOKENS.has(t));
  return hasCashew && hasTart;
}

export function cashewTartFamilyConfidenceBoost(
  rawUtterance: string,
  product: RuntimeCatalogProduct,
): number {
  if (!isCashewTartFamilyUtterance(rawUtterance)) return 0;
  if (!isCashewTartFamilyProduct(product)) return 0;
  return 0.14;
}
