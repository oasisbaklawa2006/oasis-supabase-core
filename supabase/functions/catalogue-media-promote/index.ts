import { createClient } from "npm:@supabase/supabase-js@2.95.0";
import {
  attemptPromotedPath,
  confirmStorageCopy,
  definiteClaimRefusal,
  isCanonicalSupabaseOrigin,
  planPromotion,
  PUBLIC_BUCKET,
  publicUrlFor,
  STAGING_BUCKET,
} from "../_shared/catalogueMediaPromotion.ts";

// Governed promotion of a reviewed media draft: product-media-staging -> product-media, then approval.
// Authority: caller must be an authenticated catalogue reviewer (checked here AND inside the database
// function). Service credentials are used ONLY for the Storage byte copy and for reading the draft
// to report the outcome. Approval runs as the caller so the audit trail names the reviewer.
// Approval and cleanup are serialised per draft by a database claim (see migration 20261202092000): the
// object is deleted only after the database confirms the draft is not, and can no longer be, approved.
// A claim left in 'claimed'/'cleanup' past its lease is the durable record of a retained object.

Deno.serve(async (req) => {
  // Match an explicitly configured Studio origin; never authorize arbitrary preview origins.
  // Server-to-server calls without Origin still require the same authenticated reviewer.
  const requestedOrigin = req.headers.get("Origin");
  const configuredOrigin = Deno.env.get("AI_STUDIO_MEDIA_ALLOWED_ORIGIN")
    ?.trim();
  const allowedOrigin = requestedOrigin && requestedOrigin === configuredOrigin
    ? requestedOrigin
    : null;
  const corsHeaders: Record<string, string> = { "Vary": "Origin" };
  if (allowedOrigin) {
    corsHeaders["Access-Control-Allow-Origin"] = allowedOrigin;
  }
  const json = (body: unknown, status: number) =>
    new Response(JSON.stringify(body), {
      status,
      headers: {
        ...corsHeaders,
        "Content-Type": "application/json",
        "Cache-Control": "no-store",
      },
    });

  if (requestedOrigin && !allowedOrigin) {
    return json({ error: "origin_not_allowed" }, 403);
  }
  if (req.method === "OPTIONS") {
    if (!allowedOrigin) return json({ error: "origin_not_allowed" }, 403);
    return new Response(null, {
      status: 204,
      headers: {
        ...corsHeaders,
        "Access-Control-Allow-Headers":
          "authorization, content-type, x-client-info, apikey",
        "Access-Control-Allow-Methods": "POST, OPTIONS",
        "Access-Control-Max-Age": "600",
        "Cache-Control": "no-store",
      },
    });
  }
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);
  const authorization = req.headers.get("Authorization");
  const url = Deno.env.get("SUPABASE_URL");
  const anon = Deno.env.get("SUPABASE_ANON_KEY") ??
    Deno.env.get("SUPABASE_PUBLISHABLE_KEY");
  const service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!authorization?.startsWith("Bearer ") || !url || !anon || !service) {
    return json({ error: "unauthorized" }, 401);
  }

  // The SQL URL binding deliberately supports only canonical hosted project origins.
  if (!isCanonicalSupabaseOrigin(url)) {
    return json({ error: "promotion_origin_not_configured" }, 503);
  }

  let draftId: string | null = null;
  try {
    const body = await req.json();
    draftId = typeof body?.draft_id === "string" ? body.draft_id : null;
  } catch { /* handled below */ }
  if (!draftId) return json({ error: "draft_id_required" }, 400);

  const asUser = createClient(url, anon, {
    global: { headers: { Authorization: authorization } },
  });
  const { data: who, error: whoError } = await asUser.auth.getUser(
    authorization.slice(7),
  );
  if (whoError || !who.user?.id) return json({ error: "unauthorized" }, 401);
  const { data: isReviewer, error: reviewerError } = await asUser.rpc(
    "is_catalogue_reviewer",
  );
  if (reviewerError || isReviewer !== true) {
    return json({ error: "reviewer_required" }, 403);
  }

  const admin = createClient(url, service, { auth: { persistSession: false } });
  const { data: draft, error: draftError } = await admin
    .from("catalogue_media_submissions")
    .select("id,status,operation,submitted_by,payload")
    .eq("id", draftId)
    .maybeSingle();
  if (draftError || !draft) return json({ error: "draft_not_found" }, 404);

  if (draft.status === "approved" && draft.payload?.promotion?.promoted_path) {
    return json({ ok: true, already_approved: true }, 200);
  }

  const planned = planPromotion(draft);
  if (!planned.ok) {
    return json({ error: "not_promotable", reason: planned.reason }, 409);
  }
  const { plan } = planned;

  // Claim the draft. The database arbitrates: it verifies owner/folder/provenance, and serialises this
  // attempt against every other approval or cleanup for the same draft. Nothing is copied unless the
  // claim is held.
  const requestToken = crypto.randomUUID();
  const claimArgs = { p_draft_id: plan.draftId, p_request_token: requestToken };
  // Recover the same acquisition if its response was lost. No copy starts until
  // the server has separately committed the dispatch fence for this token.
  let acquisition = await asUser.rpc(
    "catalogue_media_promotion_claim_v1",
    claimArgs,
  );
  if (acquisition.error) {
    const refusal = definiteClaimRefusal(acquisition.error);
    if (refusal) {
      return json({ error: "provenance_refused", detail: refusal }, 409);
    }
    // An initial ambiguous response may have committed. Even a definite
    // refusal on retry cannot prove the earlier attempt did not commit.
    acquisition = await asUser.rpc(
      "catalogue_media_promotion_claim_v1",
      claimArgs,
    );
  }
  if (acquisition.error) {
    return json({ error: "claim_outcome_unknown" }, 202);
  }
  const claim = acquisition.data;
  if (claim?.state === "approved") {
    return json({ ok: true, already_approved: true }, 200);
  }
  if (claim?.state === "busy") {
    return json({ error: "promotion_in_progress" }, 409);
  }
  if (
    claim?.state === "cleanup_pending" || claim?.state === "recovery_pending"
  ) {
    return json({ error: "cleanup_pending_operator_review" }, 409);
  }
  const promotedPath = typeof claim?.claim_token === "string"
    ? attemptPromotedPath(plan.promotedPath, claim.claim_token)
    : null;
  if (
    claim?.state !== "claimed" || !promotedPath ||
    claim.promoted_path !== promotedPath ||
    claim.staging_path !== plan.stagingPath ||
    typeof claim.claim_token !== "string"
  ) {
    return json({ error: "provenance_refused", detail: "claim mismatch" }, 409);
  }
  const claimToken: string = claim.claim_token;

  const { data: started, error: startError } = await admin.rpc(
    "catalogue_media_promotion_copy_started_v1",
    { p_draft_id: plan.draftId, p_claim_token: claimToken },
  );
  if (startError || started !== true) {
    return json({ error: "copy_start_unconfirmed" }, 202);
  }

  // A rejected or lost Storage response does not prove the server stopped copying.
  // Never release an ambiguous attempt: its durable claim blocks a successor.
  const copyConfirmed = await confirmStorageCopy(async () => {
    const copy = await admin.storage.from(STAGING_BUCKET).copy(
      plan.stagingPath,
      promotedPath,
      { destinationBucket: PUBLIC_BUCKET },
    );
    return !copy.error;
  });
  if (!copyConfirmed) {
    console.error(
      "catalogue-media-promote: copy outcome unknown; claim retained",
      plan.draftId,
      promotedPath,
    );
    return json(
      { error: "copy_outcome_unknown", promoted_path: promotedPath },
      202,
    );
  }

  // Only the server may record a positive copy acknowledgement. An uncertain
  // acknowledgement of this RPC is also fail-closed: do not approve or clean up.
  const { data: recorded, error: recordError } = await admin.rpc(
    "catalogue_media_promotion_copy_confirmed_v1",
    { p_draft_id: plan.draftId, p_claim_token: claimToken },
  );
  if (recordError || recorded !== true) {
    return json({
      error: "copy_confirmation_unknown",
      promoted_path: promotedPath,
    }, 202);
  }

  const { data: approved, error: approveError } = await asUser.rpc(
    "approve_catalogue_media_with_promotion_v1",
    {
      p_draft_id: plan.draftId,
      p_public_url: publicUrlFor(url, promotedPath),
      p_claim_token: claimToken,
    },
  );
  if (!approveError) {
    return json({
      ok: true,
      promoted_path: promotedPath,
      approval: approved,
    }, 200);
  }

  // An RPC error is NOT proof of rollback (a transport failure can hide a committed approval). The
  // release call below is the authority: it waits for any in-flight approval of this draft, and only
  // permits deletion when the draft is not (and can no longer be) approved under this claim.
  const outcome = await releaseAndClean(
    asUser,
    admin,
    plan.draftId,
    claimToken,
  );
  if (outcome === "approved") {
    return json({
      ok: true,
      promoted_path: promotedPath,
      reconciled: true,
    }, 200);
  }
  if (outcome === "cleaned") {
    return json({
      error: "approval_failed",
      detail: approveError.message.slice(0, 200),
    }, 409);
  }
  console.error(
    "catalogue-media-promote: cleanup not completed; claim left in cleanup/claimed for operator review",
    plan.draftId,
    promotedPath,
    outcome,
  );
  if (outcome === "unknown") {
    // Neither approval nor release could be confirmed: the approval may have committed.
    return json({
      error: "approval_outcome_unknown",
      promoted_path: promotedPath,
    }, 202);
  }
  return json({
    error: "approval_failed_cleanup_pending",
    promoted_path: promotedPath,
    detail: approveError.message.slice(0, 200),
  }, 500);
});

type ReleaseOutcome =
  | "approved"
  | "cleaned"
  | "kept"
  | "cleanup_failed"
  | "unknown";

// Ask the database whether the object may be deleted. The release RPC runs under the draft row lock, so it
// waits for any approval in flight; if the draft is approved it forbids cleanup. Only a permitted
// cleanup deletes the object, and the claim stays in 'cleanup' (durable record) until deletion succeeds.
async function releaseAndClean(
  // deno-lint-ignore no-explicit-any
  asUser: any,
  // deno-lint-ignore no-explicit-any
  admin: any,
  draftId: string,
  claimToken: string,
): Promise<ReleaseOutcome> {
  const { data: release, error } = await asUser.rpc(
    "catalogue_media_promotion_release_v1",
    { p_draft_id: draftId, p_claim_token: claimToken },
  );
  if (error || !release) return "unknown";
  if (release.reason === "approved") return "approved";
  if (
    release.cleanup_allowed !== true ||
    typeof release.promoted_path !== "string"
  ) {
    return "kept";
  }
  const removal = await admin.storage.from(PUBLIC_BUCKET).remove([
    release.promoted_path,
  ]);
  if (removal.error) return "cleanup_failed";
  const { data: done, error: doneError } = await admin.rpc(
    "catalogue_media_promotion_cleanup_done_v1",
    { p_draft_id: draftId, p_claim_token: claimToken },
  );
  return doneError || done !== true ? "cleanup_failed" : "cleaned";
}
