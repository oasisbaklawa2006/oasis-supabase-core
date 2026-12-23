import { corsHeaders } from "npm:@supabase/supabase-js@2.95.0/cors";
import { createClient } from "npm:@supabase/supabase-js@2.95.0";
import { verifyMetaWebhookSignature } from "./_shared/metaSignature.ts";
import { resolveInboundAtEdge } from "./_shared/resolveInboundAtEdge.ts";
import { projectServiceConfig } from "../_shared/projectEnv.ts";

/**
 * Phase 2F — Meta WhatsApp webhook with signature verification and edge resolver ingest.
 * Draft-only path — no orders, stock, finance, dispatch, or outbound replies.
 */

type WebhookBody = {
  provider?: "meta_whatsapp" | "test";
  provider_message_id?: string | null;
  sender_phone?: string | null;
  sender_name?: string | null;
  message_body?: string | null;
  message_type?: string | null;
  received_at?: string | null;
  raw_payload?: Record<string, unknown> | null;
};

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function record(value: unknown): Record<string, unknown> {
  return isRecord(value) ? value : {};
}

function firstRecord(value: unknown): Record<string, unknown> {
  return record(Array.isArray(value) ? value.at(0) : undefined);
}

function textOrNull(value: unknown): string | null {
  return typeof value === "string" && value ? value : null;
}

/** Meta sends epoch seconds. An unusable value falls back to the arrival time. */
function receivedAt(timestamp: unknown): string {
  const date = new Date(Number(timestamp || NaN) * 1000);
  return Number.isNaN(date.getTime()) ? new Date().toISOString() : date.toISOString();
}

/** The text a sender typed or tapped, whichever kind of message carried it. */
function messageText(message: Record<string, unknown>): string | null {
  const interactive = record(message.interactive);
  return textOrNull(record(message.text).body) ??
    textOrNull(record(message.button).text) ??
    textOrNull(record(interactive.button_reply).title) ??
    textOrNull(record(interactive.list_reply).title);
}

function list(value: unknown): unknown[] {
  return Array.isArray(value) ? value : [];
}

/** Every message in the payload; Meta can batch several. Status callbacks yield none. */
export function extractFromMeta(raw: Record<string, unknown>) {
  return list(raw.entry)
    .flatMap((entry) => list(record(entry).changes))
    .flatMap((change) => {
      const value = record(record(change).value);
      return list(value.messages).map((item) => {
        const message = record(item);
        const contact = record(
          list(value.contacts).find((c) => record(c).wa_id === message.from) ?? firstRecord(value.contacts),
        );
        return {
          provider_message_id: message.id ? String(message.id) : null,
          sender_phone: message.from ? String(message.from) : null,
          sender_name: textOrNull(record(contact.profile).name),
          message_body: messageText(message),
          message_type: message.type ? String(message.type) : "text",
          received_at: receivedAt(message.timestamp),
        };
      });
    });
}

type Outcome = { status: number; body: Record<string, unknown> };

async function ingest(
  input: WebhookBody,
  provider: string,
  raw_payload: Record<string, unknown>,
): Promise<Outcome> {
  const sender_phone = String(input.sender_phone ?? "").trim();
  const message_body = String(input.message_body ?? "").trim();
  const message_type = String(input.message_type ?? "text");

  if (!sender_phone) return { status: 400, body: { ok: false, error: "sender_phone is required" } };
  if (message_type !== "text" && message_type !== "interactive" && message_type !== "button") {
    return { status: 200, body: { ok: true, ignored: true, reason: `unsupported message type: ${message_type}` } };
  }
  if (!message_body) {
    return { status: 400, body: { ok: false, error: "message_body is required for text messages" } };
  }

  const project = projectServiceConfig();
  if (!project) return { status: 503, body: { ok: false, error: "service_configuration_unavailable" } };
  const admin = createClient(project.url, project.serviceKey);

  const resolved = await resolveInboundAtEdge(admin, message_body);

  const { data, error } = await admin.rpc("ingest_whatsapp_inbound_message", {
    _provider_message_id: input.provider_message_id,
    _sender_phone: sender_phone,
    _sender_name: input.sender_name,
    _message_body: message_body,
    _message_type: message_type,
    _received_at: input.received_at,
    _raw_payload: { ...raw_payload, webhook_provider: provider },
    _resolver_status: resolved.resolver_status,
    _resolver_result_json: resolved.resolver_result_json,
  });

  if (error) {
    console.error("[whatsapp-studio-inbox-webhook] ingest failed:", error.message);
    return { status: 500, body: { ok: false, error: "ingest_failed" } };
  }

  return {
    status: 200,
    body: {
      ok: true,
      message_id: data?.id,
      resolver_status: data?.resolver_status ?? resolved.resolver_status,
      order_quantity: resolved.resolver_result_json?.order_quantity ?? 1,
    },
  };
}

export async function handleRequest(req: Request): Promise<Response> {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });

  const url = new URL(req.url);
  if (req.method === "GET") {
    const mode = url.searchParams.get("hub.mode");
    const token = url.searchParams.get("hub.verify_token");
    const challenge = url.searchParams.get("hub.challenge");
    const verifyToken = Deno.env.get("WHATSAPP_WEBHOOK_VERIFY_TOKEN") ?? "";
    if (mode === "subscribe" && token && token === verifyToken && challenge) {
      return new Response(challenge, { status: 200, headers: corsHeaders });
    }
    return json({ ok: false, error: "invalid verification request" }, 403);
  }

  if (req.method !== "POST") {
    return json({ ok: false, error: "method not allowed" }, 405);
  }

  try {
    const rawBody = await req.text();
    let parsed: unknown;
    try {
      parsed = JSON.parse(rawBody || "{}");
    } catch {
      return json({ ok: false, error: "invalid_json" }, 400);
    }
    const body = record(parsed) as WebhookBody | Record<string, unknown>;
    const provider =
      (body as WebhookBody).provider ??
      ((body as Record<string, unknown>).entry ? "meta_whatsapp" : "test");

    const appSecret = Deno.env.get("WHATSAPP_APP_SECRET") ?? "";
    const allowTestWebhook = Deno.env.get("ALLOW_TEST_WEBHOOK") === "true";

    if (provider === "meta_whatsapp") {
      if (!appSecret) {
        return json({ ok: false, error: "WHATSAPP_APP_SECRET is not configured" }, 503);
      }
      const signature = req.headers.get("x-hub-signature-256");
      const valid = await verifyMetaWebhookSignature(rawBody, signature, appSecret);
      if (!valid) {
        return json({ ok: false, error: "invalid webhook signature" }, 401);
      }
    } else if (!allowTestWebhook) {
      return json({ ok: false, error: "test webhook provider is disabled" }, 403);
    }

    const raw_payload = ((body as WebhookBody).raw_payload ?? body) as Record<string, unknown>;
    if (provider !== "meta_whatsapp") {
      const result = await ingest(body as WebhookBody, provider, raw_payload);
      return json(result.body, result.status);
    }

    // Delivery receipts carry no messages and must be acknowledged, or Meta retries them.
    const messages = extractFromMeta(raw_payload);
    let outcome: Outcome = { status: 200, body: { ok: true, ignored: true, reason: "no messages" } };
    for (const message of messages) {
      const result = await ingest(message, provider, raw_payload);
      // A message that can never be stored must not block the ones after it.
      if (result.status >= 500) return json(result.body, result.status);
      outcome = result.status === 200 ? result : { status: 200, body: { ok: true, ignored: true, ...result.body } };
    }
    return json(outcome.body, outcome.status);
  } catch (e) {
    console.error("[whatsapp-studio-inbox-webhook] failed:", e instanceof Error ? e.message : e);
    return json({ ok: false, error: "internal_error" }, 500);
  }
}

function json(body: unknown, status: number) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

if (import.meta.main) Deno.serve(handleRequest);
