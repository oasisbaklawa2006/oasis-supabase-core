/**
 * WA-18 canonical Core scan submission and authenticated Central readback.
 * CANDIDATE only: requires an independently implemented, HMAC-signed Central
 * ingest + readback service. Never substitutes a local ledger receipt for it.
 */
import { serve } from "https://deno.land/std@0.224.0/http/server.ts";
import { createClient } from "npm:@supabase/supabase-js@2.49.10";
import { canonicalIngestBody } from "./proof.ts";
import {
  assertMatchingReceipt, centralIngest, centralReadback, recoverUncertainIngest, UncertainIngest,
} from "./centralTransport.ts";

type Obj = Record<string, unknown>;
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Content-Type": "application/json",
};
const reply = (status: number, body: Obj) =>
  new Response(JSON.stringify(body), { status, headers: cors });
const validUuid = (x: unknown): x is string =>
  typeof x === "string" && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(x);
function claims(token: string): Obj | null {
  try {
    const part = token.split(".")[1];
    if (!part) return null;
    const padded = part.replace(/-/g, "+").replace(/_/g, "/");
    return JSON.parse(atob(padded.padEnd(Math.ceil(padded.length / 4) * 4, "="))) as Obj;
  } catch { return null; }
}
export async function handleScanRequest(request: Request, clientFactory = createClient): Promise<Response> {
  if (request.method === "OPTIONS") return new Response(null, { headers: cors });
  if (request.method !== "POST") return reply(405, { error: "method_not_allowed" });
  const jwt = request.headers.get("authorization")?.match(/^Bearer (.+)$/i)?.[1];
  if (!jwt) return reply(401, { error: "unauthenticated" });

  const endpoint = Deno.env.get("SUPABASE_URL");
  const anon = Deno.env.get("SUPABASE_ANON_KEY");
  const service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!endpoint || !anon || !service) return reply(503, { error: "backend_unconfigured" });

  const admin = clientFactory(endpoint, service, { auth: { persistSession: false } });
  const { data: auth, error: authError } = await admin.auth.getUser(jwt);
  if (authError || !auth.user) return reply(401, { error: "unauthenticated" });
  // Claims are decoded only AFTER Auth verifies the bearer. Do not trust
  // user_metadata or accept an operator identity from the request body.
  const verifiedClaims = claims(jwt);
  if (verifiedClaims?.sub !== auth.user.id || !validUuid(verifiedClaims.session_id)) {
    return reply(401, { error: "invalid_session" });
  }
  const actor = auth.user.id, sessionId = verifiedClaims.session_id;
  const scoped = clientFactory(endpoint, anon, {
    auth: { persistSession: false },
    global: { headers: { Authorization: "Bearer " + jwt } },
  });
  const { data: mayDispatch, error: roleError } = await scoped.rpc("trace_role_allowed_v1", {
    p_action: "dispatch",
  });
  // Security operators have an explicit role outside the Trace dispatch action.
  // Read authoritative DB-backed roles under the verified caller JWT; never
  // accept user_metadata, request-body roles or unverified claim strings.
  const { data: assignedRoles, error: rolesError } = await scoped.rpc("get_current_user_roles");
  const securityAllowed = !rolesError && Array.isArray(assignedRoles) &&
    assignedRoles.some((value: unknown) =>
      typeof value === "string" && ["SECURITY", "GATE_SECURITY"].includes(value.toUpperCase()));
  if (!(!roleError && mayDispatch === true) && !securityAllowed) {
    if (roleError || rolesError) return reply(503, { error: "role_lookup_unavailable" });
    return reply(403, { error: "forbidden" });
  }

  let body: Obj;
  try {
    const raw: unknown = await request.json();
    if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
      return reply(400, { error: "invalid_request" });
    }
    body = raw as Obj;
  } catch { return reply(400, { error: "invalid_request" }); }
  const key = typeof body.idempotency_key === "string" ? body.idempotency_key.trim() : "";
  if (!key || key.length > 512) return reply(400, { error: "invalid_request" });

  const ingestUrl = Deno.env.get("CENTRAL_SCAN_INGEST_URL");
  const readbackUrl = Deno.env.get("CENTRAL_SCAN_READBACK_URL");
  const secret = Deno.env.get("CENTRAL_SCAN_SHARED_SECRET");
  const rpcRead = async () => admin.rpc("trace_scan_readback_v1", {
    p_operator_id: actor, p_session_id: sessionId, p_idempotency_key: key,
  });

  if (body.action === "readback") {
    const { data: prior, error } = await rpcRead();
    if (error) return error.code === "42501"
      ? reply(403, { error: "readback_denied" })
      : reply(503, { error: "ledger_read_unavailable", status: "retry_pending", idempotency_key: key });
    if (prior?.status !== "submitted" || prior?.readback_state !== "confirmed")
      return reply(202, { ok: false, status: prior?.status, readback_state: "unverified", idempotency_key: key });
    if (!readbackUrl || !secret) return reply(503, { error: "central_readback_unconfigured" });
    try {
      const current = await centralReadback(secret, key);
      assertMatchingReceipt(current, prior, key);
      // Revalidate ownership/session and receipt after the asynchronous provider call.
      const { data: latest, error: latestError } = await rpcRead();
      if (latestError?.code === "42501") return reply(403, { error: "readback_denied" });
      if (latestError || latest?.readback_state !== "confirmed") throw new Error("LEDGER_READ_UNAVAILABLE");
      assertMatchingReceipt(latest, prior, key);
      return reply(200, { ok: true, status: "submitted", readback_state: "confirmed",
        central_reference: latest.central_reference, submitted_at: latest.submitted_at,
        idempotency_key: key });
    } catch { return reply(503, { ok: false, status: "retry_pending", error: "central_readback_unverified" }); }
  }
  if (body.action !== undefined && body.action !== "submit") return reply(400, { error: "invalid_action" });
  if (!body.payload || typeof body.payload !== "object" || Array.isArray(body.payload)) {
    return reply(400, { error: "invalid_request" });
  }
  const payload = { ...body.payload as Obj };
  if (typeof payload.order_id === "string") payload.order_id = payload.order_id.trim().toLowerCase();
  const historyId = body.scan_history_id === null || body.scan_history_id === undefined
    ? null : body.scan_history_id;
  if (historyId !== null && !validUuid(historyId)) return reply(400, { error: "invalid_request" });

  const { data: claimed, error: claimError } = await admin.rpc("trace_scan_claim_v1", {
    p_operator_id: actor, p_session_id: sessionId, p_idempotency_key: key,
    p_payload: payload, p_scan_history_id: historyId,
  });
  if (claimError || !claimed || claimed.idempotency_key !== key) {
    const code = claimError?.code;
    return reply(code === "42501" ? 403 : code === "23505" ? 409 : code === "22023" ? 400 : 503,
      { error: code === "42501" ? "forbidden" : code === "23505" ? "idempotency_conflict" : code === "22023" ? "invalid_request" : "ledger_claim_unavailable" });
  }
  if (!readbackUrl || !secret) {
    return reply(503, { error: "central_transport_unconfigured", status: "retry_pending", idempotency_key: key });
  }

  try {
    let independent: Obj;
    if (claimed.status === "submitted" && claimed.readback_state === "confirmed") {
      const { data: prior, error } = await rpcRead();
      if (error || prior?.readback_state !== "confirmed") throw new Error("LEDGER_READ_UNAVAILABLE");
      independent = await centralReadback(secret, key);
      assertMatchingReceipt(independent, prior, key);
    } else {
      // Serialize the canonical payload once. The provider persists the digest of
      // these exact bytes, independently of any later retry request.
      const raw = canonicalIngestBody(key, payload);
      if (!ingestUrl && claimed.duplicate !== true) {
        return reply(503, { error: "central_transport_unconfigured", status: "retry_pending", idempotency_key: key });
      }
      let initial: Obj | undefined;
      if (ingestUrl) {
        try { initial = await centralIngest(secret, key, raw); }
        catch (error) { if (!(error instanceof UncertainIngest)) throw error; }
      }
      if (initial) {
        independent = await centralReadback(secret, key);
        assertMatchingReceipt(independent, initial, key);
      } else {
        independent = await recoverUncertainIngest(secret, key, raw);
      }
    }
    const { data: committed, error: confirmError } = await admin.rpc("trace_scan_confirm_v1", {
      p_operator_id: actor, p_session_id: sessionId, p_idempotency_key: key,
      p_central_reference: independent.central_reference,
      p_central_submitted_at: independent.submitted_at,
    });
    if (confirmError || committed?.readback_state !== "confirmed") throw new Error("LEDGER_CONFIRM_FAILED");
    assertMatchingReceipt(committed, independent, key);
    return reply(200, { ok: true, duplicate: claimed.duplicate === true, status: "submitted",
      readback_state: "confirmed", idempotency_key: key, central_reference: committed.central_reference,
      submitted_at: committed.submitted_at });
  } catch {
    // Central may have processed a timed-out request. Preserve key for safe
    // re-probe; never acknowledge until independent Central readback succeeds.
    return reply(503, { ok: false, status: "retry_pending", idempotency_key: key,
      error: "central_confirmation_unavailable" });
  }
}

if (import.meta.main) serve(request => handleScanRequest(request));
