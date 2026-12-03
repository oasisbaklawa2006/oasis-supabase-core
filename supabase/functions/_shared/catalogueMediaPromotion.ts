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

// A regex (not a quoted literal) so the release tooling's import scanner does not read a path segment as an import specifier.
const PARENT_SEGMENT = /(^|\/)\.\.(\/|$)/;

export const isGovernedStagingPath = (path: string): boolean =>
  STAGING_PATH.test(path) && !PARENT_SEGMENT.test(path);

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

/** Convert the base per-draft plan into a unique destination for this claim. */
export function attemptPromotedPath(
  basePath: string,
  claimToken: string,
): string | null {
  if (!UUID.test(claimToken)) return null;
  const match = /^(.+)\.([a-z0-9]+)$/.exec(basePath);
  if (!match || !EXTENSIONS.has(match[2])) return null;
  return `${match[1]}/${claimToken.toLowerCase()}.${match[2]}`;
}

/** Public URL for the promoted object; must match what the database function recomputes. */
export const publicUrlFor = (
  supabaseUrl: string,
  promotedPath: string,
): string =>
  `${
    supabaseUrl.replace(/\/+$/, "")
  }/storage/v1/object/public/${PUBLIC_BUCKET}/${promotedPath}`;

/** Only an affirmative Storage response proves that the copy is no longer in flight. */
export async function confirmStorageCopy(
  copy: () => Promise<boolean>,
): Promise<boolean> {
  try {
    return (await copy()) === true;
  } catch {
    return false;
  }
}

/** Match the hosted project origin accepted by the SQL approval URL binding. */
export function isCanonicalSupabaseOrigin(url: string): boolean {
  return /^https:\/\/[a-z0-9-]+\.supabase\.co$/.test(url);
}

/** Only explicit, allowlisted database refusals prove the initial claim did not commit. */
export function definiteClaimRefusal(
  error: { code?: string; message?: string },
): string | null {
  if (error.code !== "P0001" || typeof error.message !== "string") return null;
  const messages = new Set([
    "Catalogue reviewer permission required",
    "Only pending_approval create drafts can be promoted",
    "Draft has no staged object to promote",
    "Staging path is not in the governed layout",
    "Draft already carries a file_url; refusing to overwrite",
    "Draft product does not exist",
    "Staged object folder does not belong to the draft product",
    "Staged object not found",
    "Staged object owner does not match the draft submitter",
    "Unsupported media extension",
  ]);
  if (messages.has(error.message)) return error.message;
  if (/^Draft not found: [0-9a-f-]{36}$/.test(error.message)) {
    return "Draft not found";
  }
  return null;
}
