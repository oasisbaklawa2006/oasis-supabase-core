import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient } from "npm:@supabase/supabase-js@2.95.0";
import { requireInternalStaff } from "../_shared/requireInternalStaff.ts";
import { claimNextOperatorReply, dispatchClaimedOperatorReply, OperatorReplyDispatchError } from "../_shared/whatsappOperatorReplyDispatch.ts";

const headers = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Content-Type": "application/json" };
const reply = (body: Record<string, unknown>, status: number) => new Response(JSON.stringify(body), { status, headers });

serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers });
  if (req.method !== "POST") return reply({ success: false, error: "Method not allowed" }, 405);
  const authorization = await requireInternalStaff(req);
  if (!authorization.ok || authorization.caller.kind !== "staff") return reply({ success: false, error: authorization.ok ? "Staff session required" : authorization.error }, authorization.ok ? 403 : authorization.status);
  const authHeader = req.headers.get("Authorization");
  const url = Deno.env.get("SUPABASE_URL");
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!authHeader || !url || !anonKey || !serviceKey) return reply({ success: false, error: "Service configuration unavailable" }, 500);
  try {
    const body = await req.json();
    if (![body.packet_id, body.contact_id, body.phone_number, body.message, body.idempotency_key].every((v) => typeof v === "string" && v.trim())) return reply({ success: false, error: "packet_id, contact_id, phone_number, message and idempotency_key are required" }, 400);
    const userClient = createClient(url, anonKey, { global: { headers: { Authorization: authHeader } }, auth: { persistSession: false } });
    const admin = createClient(url, serviceKey, { auth: { persistSession: false } });
    const queued = await userClient.rpc("enqueue_whatsapp_operator_reply", { p_packet_id: body.packet_id, p_contact_id: body.contact_id, p_recipient_phone: body.phone_number, p_message_body: body.message, p_idempotency_key: body.idempotency_key, p_potential_order_id: body.potential_order_id ?? null, p_clarification_task_id: body.clarification_task_id ?? null, p_message_type: body.template_name ? "TEMPLATE" : "TEXT", p_template_name: body.template_name ?? null, p_template_language: body.template_language ?? null, p_media_reference: null, p_disclosure_scope: body.disclosure_scope ?? [] });
    if (queued.error || !queued.data?.id) return reply({ success: false, error: queued.error?.message ?? "Core enqueue failed" }, 403);
    if (["ACCEPTED", "DELIVERED", "READ"].includes(queued.data.status)) return reply({ success: true, reply_id: queued.data.id, status: queued.data.status }, 200);
    if (queued.data.status === "ACCEPTANCE_UNKNOWN") return reply({ success: false, reply_id: queued.data.id, status: queued.data.status, error: "Provider acceptance is being reconciled; retry suppressed" }, 202);
    const claimed = await claimNextOperatorReply(admin, `operator-edge:${authorization.caller.userId}`, queued.data.id);
    if (!claimed) return reply({ success: false, reply_id: queued.data.id, error: "Reply already processing or not retryable" }, 409);
    // Use the same durable send fence and receipt correlation as the consumer.
    // A provider queue UUID and a wamid are persisted together by the Core RPC.
    try {
      const outcome = await dispatchClaimedOperatorReply(admin, claimed);
      if (outcome.status === "ACCEPTANCE_UNKNOWN") {
        return reply({ success: false, reply_id: claimed.id, status: outcome.status, error: "Provider acceptance unknown; duplicate retry suppressed" }, 202);
      }
      if (!["ACCEPTED", "DELIVERED", "READ"].includes(outcome.status)) {
        return reply({ success: false, reply_id: claimed.id, status: outcome.status, error: "Provider rejected reply" }, 502);
      }
      return reply({ success: true, reply_id: claimed.id, provider_message_id: outcome.provider_message_id, status: outcome.status }, 200);
    } catch (error) {
      if (error instanceof OperatorReplyDispatchError) {
        if (error.code === "PROVIDER_NOT_CONFIGURED") {
          return reply({ success: false, reply_id: claimed.id, error: "WhatsApp provider unavailable" }, 503);
        }
        // A failed fence, acceptance write or quarantine write is not permission to resend.
        if (error.stopBatch) {
          return reply({ success: false, reply_id: claimed.id, status: "RECONCILIATION_PENDING", error: "Send state requires reconciliation" }, 202);
        }
      }
      throw error;
    }
  } catch (error) {
    console.error("[whatsapp-operator-reply]", error instanceof Error ? error.message : "unknown error");
    return reply({ success: false, error: "Unable to process operator reply" }, 500);
  }
});
