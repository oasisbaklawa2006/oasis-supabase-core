// MSG91 Delivery Webhook
// ----------------------
// Receives "On Delivered" / status callback events from MSG91 and logs them
// into `public.auth_logs` for War Room login-success analytics.
//
// verify_jwt = false. MSG91 does not send a JWT; the caller must present the
// shared secret MSG91_WEBHOOK_SECRET in the x-msg91-webhook-secret header
// (configured as a custom header on the MSG91 webhook). Fails closed.
import { createClient } from "npm:@supabase/supabase-js@2.45.0";
import { matchesServiceRoleToken } from "../_shared/requireInternalStaff.ts";

function json(body: unknown, status: number): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

function fieldsOf(value: unknown): Map<string, unknown> {
  return new Map(typeof value === "object" && value !== null ? Object.entries(value) : []);
}

function pick(obj: unknown, keys: string[]): string | null {
  const fields = fieldsOf(obj);
  for (const k of keys) {
    const v = fields.get(k);
    if (v !== undefined && v !== null && String(v).length > 0) return String(v);
  }
  return null;
}

export async function handleRequest(req: Request): Promise<Response> {
  if (req.method !== "POST") {
    return json({ ok: false, error: "method_not_allowed" }, 405);
  }

  const expected = (Deno.env.get("MSG91_WEBHOOK_SECRET") ?? "").trim();
  if (!expected) {
    console.error("[msg91-webhook] MSG91_WEBHOOK_SECRET is not configured");
    return json({ ok: false, error: "webhook_not_configured" }, 503);
  }
  const provided = req.headers.get("x-msg91-webhook-secret") ?? "";
  if (!provided || !(await matchesServiceRoleToken(provided, expected))) {
    return json({ ok: false, error: "unauthorized" }, 401);
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? "";
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  const supabaseAdmin = supabaseUrl && serviceKey
    ? createClient(supabaseUrl, serviceKey, { auth: { persistSession: false, autoRefreshToken: false } })
    : null;

  // Read the body once: after a failed req.json() it cannot be read again.
  const rawBody = await req.text().catch(() => "");
  let payload: unknown;
  try {
    payload = JSON.parse(rawBody);
  } catch {
    payload = { raw: rawBody };
  }

  // MSG91 wraps events in either a flat object or { data: [...] } array.
  const wrapped = fieldsOf(payload).get("data");
  const events: unknown[] = Array.isArray(wrapped)
    ? wrapped
    : Array.isArray(payload)
      ? payload
      : [payload];

  const rows = events.map((ev) => {
    const status = pick(ev, ["status", "delivery_status", "state"]);
    const event_name = pick(ev, ["event", "event_name", "eventName", "type"]) || "delivery";
    const failure_reason = pick(ev, ["failure_reason", "failureReason", "err", "error", "errorMessage", "reason", "description"]);
    return {
      event_type: event_name,
      event_name,
      phone: pick(ev, ["telNum", "mobile", "phone", "to", "number"]),
      channel: pick(ev, ["channel", "route", "service"]),
      status,
      failure_reason,
      request_id: pick(ev, ["requestId", "request_id", "id", "messageId"]),
      description: pick(ev, ["description", "message", "reason"]),
      raw_payload: ev ?? {},
    };
  });

  if (!supabaseAdmin) {
    console.error("[msg91-webhook] service role unavailable — cannot persist", rows.length, "events");
    return json({ ok: false, error: "service_role_unavailable" }, 500);
  }

  try {
    const { error } = await supabaseAdmin.from("auth_logs").insert(rows);
    if (error) {
      console.error("[msg91-webhook] insert failed:", error.message);
      return json({ ok: false, error: "persist_failed" }, 500);
    }

    // Real-time War Room 'Low Confidence' alert: status === "2" is MSG91's
    // numeric failure code; also catch textual failure variants.
    const failures = rows.filter(
      (r) => r.status === "2" || (typeof r.status === "string" && /fail|undeliv|reject|error/i.test(r.status)),
    );
    if (failures.length > 0) {
      try {
        const { data: admins } = await supabaseAdmin
          .from("users")
          .select("id")
          .in("role", ["ADMIN", "SUPER_ADMIN", "admin", "super_admin"])
          .limit(20);
        const adminIds = (admins ?? []).map((a: { id: string }) => a.id);
        if (adminIds.length > 0) {
          // Static text only: provider-supplied strings never reach admin notifications.
          const notifs = adminIds.map((uid) => ({
            user_id: uid,
            type: "auth_failure_low_confidence",
            message: `⚠️ Low Confidence Login (MSG91): ${failures.length} delivery failure(s). Review auth_logs.`,
            is_read: false,
          }));
          await supabaseAdmin.from("notifications").insert(notifs);
        }
      } catch (notifyErr) {
        console.warn("[msg91-webhook] admin notification soft-failed:", notifyErr);
      }
    }

    console.log(`[msg91-webhook] logged ${rows.length} delivery event(s), ${failures.length} failure(s)`);
    return json({ ok: true, logged: rows.length, failures: failures.length }, 200);
  } catch (e) {
    console.error("[msg91-webhook] fatal:", e);
    return json({ ok: false, error: "internal_error" }, 500);
  }
}

if (import.meta.main) Deno.serve(handleRequest);
