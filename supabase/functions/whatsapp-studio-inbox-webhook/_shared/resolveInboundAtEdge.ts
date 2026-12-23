import type { SupabaseClient } from "npm:@supabase/supabase-js@2.95.0";
import { loadCatalogForEdge } from "./catalogLoader.ts";
import { resolveProductUtterance } from "./runtime/resolveProductUtterance.ts";
import type { ProductUtteranceResolution } from "./runtime/types.ts";

export type EdgeResolveResult = {
  resolver_status: "resolved" | "failed";
  resolver_result_json: ProductUtteranceResolution | null;
};

export function resolveInboundAtEdge(
  admin: SupabaseClient,
  messageBody: string,
): Promise<EdgeResolveResult> {
  return loadCatalogForEdge(admin)
    .then((catalog): EdgeResolveResult => ({
      resolver_status: "resolved",
      resolver_result_json: resolveProductUtterance(messageBody, catalog),
    }))
    .catch((error: unknown): EdgeResolveResult => {
      console.error("[resolveInboundAtEdge] resolver failed:", error instanceof Error ? error.message : error);
      return { resolver_status: "failed", resolver_result_json: null };
    });
}
