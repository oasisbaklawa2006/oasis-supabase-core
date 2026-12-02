import { createClient } from "npm:@supabase/supabase-js@2.95.0";
import {
  planPromotion,
  PUBLIC_BUCKET,
  publicUrlFor,
  reconcileApproval,
  STAGING_BUCKET,
} from "../_shared/catalogueMediaPromotion.ts";

// Governed promotion of a reviewed media draft: product-media-staging -> product-media, then approval.
// Authority: caller must be an authenticated catalogue reviewer (checked here AND inside the database
// function). Service credentials are used ONLY for the Storage byte copy and for reading the draft
// to report the outcome. Approval runs as the caller so the audit trail names the reviewer.
// This function NEVER deletes the promoted object: if approval fails or its outcome is unknown the
// (public) copy is retained and reported for operator review; see the comment at the failure branch.

const json = (body: unknown, status: number) =>
  new Response(JSON.stringify(body), {
    status,
    headers: {
      "Content-Type": "application/json",
      "Cache-Control": "no-store",
    },
  });

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);
  const authorization = req.headers.get("Authorization");
  const url = Deno.env.get("SUPABASE_URL");
  const anon = Deno.env.get("SUPABASE_ANON_KEY") ??
    Deno.env.get("SUPABASE_PUBLISHABLE_KEY");
  const service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!authorization?.startsWith("Bearer ") || !url || !anon || !service) {
    return json({ error: "unauthorized" }, 401);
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

  const planned = planPromotion(draft);
  if (!planned.ok) {
    return json({ error: "not_promotable", reason: planned.reason }, 409);
  }
  const { plan } = planned;

  // Authoritative owner/folder/provenance check BEFORE any service-credential copy: nothing becomes
  // public unless the staged object belongs to this draft's submitter and this product.
  const { data: preflight, error: preflightError } = await asUser.rpc(
    "catalogue_media_promotion_preflight_v1",
    { p_draft_id: plan.draftId },
  );
  if (
    preflightError || preflight?.promoted_path !== plan.promotedPath ||
    preflight?.staging_path !== plan.stagingPath
  ) {
    return json({
      error: "provenance_refused",
      detail: preflightError?.message?.slice(0, 200) ?? "plan mismatch",
    }, 409);
  }

  const copy = await admin.storage.from(STAGING_BUCKET).copy(
    plan.stagingPath,
    plan.promotedPath,
    { destinationBucket: PUBLIC_BUCKET },
  );
  // A prior attempt for the same draft addresses the same deterministic object; reuse it.
  const alreadyThere = copy.error &&
    /already exists|Duplicate/i.test(copy.error.message ?? "");
  if (copy.error && !alreadyThere) return json({ error: "copy_failed" }, 502);

  const { data: approved, error: approveError } = await asUser.rpc(
    "approve_catalogue_media_with_promotion_v1",
    {
      p_draft_id: plan.draftId,
      p_public_url: publicUrlFor(url, plan.promotedPath),
    },
  );
  if (!approveError) {
    return json({
      ok: true,
      promoted_path: plan.promotedPath,
      approval: approved,
    }, 200);
  }

  // An RPC error is NOT proof of rollback (a transport failure can hide a committed approval).
  // Reconcile from the authoritative draft row to report the real outcome.
  const { data: after } = await admin
    .from("catalogue_media_submissions")
    .select("status,payload")
    .eq("id", plan.draftId)
    .maybeSingle();
  const outcome = reconcileApproval(after, plan.promotedPath);
  if (outcome === "approved") {
    return json({
      ok: true,
      promoted_path: plan.promotedPath,
      reconciled: true,
    }, 200);
  }
  // Never delete after an approval error. Reading the draft and removing the object are separate
  // steps, so a concurrent or in-flight approval could commit in between and be left pointing at a
  // deleted object. The retained copy is PUBLICLY readable and MAY already be (or later become)
  // referenced by an approved draft: only an operator, after confirming no approved draft references
  // this path, may remove it. It was provenance-verified by the preflight before it was copied and
  // sits at a per-draft path, but that is not secrecy. There is no durable record of retained objects
  // yet; they are identifiable only by this log line and the `promoted` path pattern.
  // Retaining is the safe failure mode, not a safe resting state.
  console.error(
    "catalogue-media-promote: approval did not complete; object retained",
    plan.promotedPath,
    outcome,
  );
  // A draft that still reads pending may have an approval transaction in flight, so a failure is
  // never reported as certain: the outcome is unknown and the client must re-check the draft.
  return json({
    error: "approval_outcome_unknown",
    promoted_path: plan.promotedPath,
    detail: approveError.message.slice(0, 200),
  }, 202);
});
