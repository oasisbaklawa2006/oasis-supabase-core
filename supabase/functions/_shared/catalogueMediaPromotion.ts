// Pure helpers for governed private-media promotion (product-media-staging -> product-media).
// The database function public.approve_catalogue_media_with_promotion_v1 re-verifies everything
// authoritatively; these checks only keep the service-credential byte copy narrow.

export const STAGING_BUCKET = "product-media-staging";
export const PUBLIC_BUCKET = "product-media";

const STAGING_PATH = /^products\/[^/\\]+\/submissions\/[^/\\]+$/;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const EXTENSIONS = new Set([
  "jpg",
  "jpeg",
  "png",
  "webp",
  "gif",
  "avif",
  "mp4",
  "webm",
  "pdf",
]);

export type PromotionDraft = {
  id: string;
  status: string;
  operation: string;
  submitted_by: string;
  payload: Record<string, unknown> | null;
};

export type PromotionPlan = {
  draftId: string;
  productId: string;
  stagingPath: string;
  promotedPath: string;
};

export type PromotionRefusal =
  | "draft_not_pending_create"
  | "no_staged_object"
  | "bad_staging_path"
  | "bad_product_id"
  | "already_has_file_url"
  | "unsupported_extension";

export const isGovernedStagingPath = (path: string): boolean =>
  STAGING_PATH.test(path) &&
  !path.split("/").some((segment) => segment === "..");

const text = (value: unknown): string | null =>
  typeof value === "string" && value.trim() ? value.trim() : null;

/** Decide whether a draft is promotable and compute the deterministic destination. */
export function planPromotion(
  draft: PromotionDraft,
): { ok: true; plan: PromotionPlan } | { ok: false; reason: PromotionRefusal } {
  if (
    draft.status !== "pending_approval" || draft.operation !== "create" ||
    !UUID.test(draft.id)
  ) {
    return { ok: false, reason: "draft_not_pending_create" };
  }
  const payload = draft.payload ?? {};
  const stagingPath = text(payload.storage_path) ?? text(payload.storagePath);
  if (!stagingPath) return { ok: false, reason: "no_staged_object" };
  if (!isGovernedStagingPath(stagingPath)) {
    return { ok: false, reason: "bad_staging_path" };
  }
  const rawProductId = text(payload.product_id);
  // PostgreSQL renders uuids lower-case; the destination must match what the database computes.
  const productId = rawProductId?.toLowerCase();
  if (!productId || !UUID.test(productId)) {
    return { ok: false, reason: "bad_product_id" };
  }
  if (text(payload.file_url) ?? text(payload.fileUrl)) {
    return { ok: false, reason: "already_has_file_url" };
  }
  const ext = /\.([a-zA-Z0-9]{1,5})$/.exec(stagingPath)?.[1]?.toLowerCase();
  if (!ext || !EXTENSIONS.has(ext)) {
    return { ok: false, reason: "unsupported_extension" };
  }
  return {
    ok: true,
    plan: {
      draftId: draft.id.toLowerCase(),
      productId,
      stagingPath,
      promotedPath:
        `products/${productId}/promoted/${draft.id.toLowerCase()}.${ext}`,
    },
  };
}

export type ApprovalReconciliation = "approved" | "still_pending" | "unknown";

/**
 * After an approval RPC error, decide what actually happened from the authoritative draft row.
 * A transport failure can hide a committed approval, and a draft that still reads "pending_approval"
 * may have an approval transaction in flight, so NO outcome other than "approved" proves failure and
 * nothing is ever deleted on the strength of this result.
 */
export function reconcileApproval(
  draft: { status?: unknown; payload?: unknown } | null | undefined,
  promotedPath: string,
): ApprovalReconciliation {
  if (!draft || typeof draft.status !== "string") return "unknown";
  const promotion =
    (draft.payload as { promotion?: { promoted_path?: unknown } } | null)
      ?.promotion;
  if (
    draft.status === "approved" || promotion?.promoted_path === promotedPath
  ) return "approved";
  if (draft.status === "pending_approval") return "still_pending";
  return "unknown";
}

/** Public URL for the promoted object; must match what the database function recomputes. */
export const publicUrlFor = (
  supabaseUrl: string,
  promotedPath: string,
): string =>
  `${
    supabaseUrl.replace(/\/+$/, "")
  }/storage/v1/object/public/${PUBLIC_BUCKET}/${promotedPath}`;
