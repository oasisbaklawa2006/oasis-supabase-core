/**
 * Automatic WhatsApp order notices, sent as approved templates. Off unless WHATSAPP_ORDER_TEMPLATES names a
 * template with its approved language, e.g. "order_confirmed:en_US".
 */
import { safeProviderMessage } from "./notifyEventAuthority.ts";

export type OrderTemplateMessage = {
  name: string;
  language: string;
  parameters: string[];
};

export type TemplateSendResult = {
  ok: boolean;
  provider: string;
  messageId?: string | null;
  status?: number;
  error?: string;
  acceptanceUnknown?: boolean;
};

type OrderFacts = { customer: string; orderNumber: string };

const NOTICES = new Map<
  string,
  { template: string; parameters: (facts: OrderFacts) => string[] }
>([
  // "Hi {{1}}, We're getting your order {{2}} ready and will let you know..."
  ["order_confirmed", {
    template: "order_confirmed",
    parameters: ({ customer, orderNumber }) => [customer, orderNumber],
  }],
  // "Hi {{1}}, Your order {{2}} has been shipped and is on the way."
  ["order_dispatched", {
    template: "order_shipped",
    parameters: ({ customer, orderNumber }) => [customer, orderNumber],
  }],
  // "Hi {{1}}, Your {{2}} has been delivered. Thank you for shopping with us."
  ["order_delivered", {
    template: "order_delivered",
    parameters: ({ customer, orderNumber }) => [
      customer,
      `order ${orderNumber}`,
    ],
  }],
]);

const TEMPLATE_NAMES = new Set(
  Array.from(NOTICES.values(), (notice) => notice.template),
);
const LANGUAGES = new Set(["en", "en_US", "en_GB"]);
const MAX_PARAMETER_LENGTH = 60;
const MAX_ATTEMPTS = 5;
const SOURCE_APPLICATION = "notify_event";

/** Any malformed, unknown or repeated entry turns every template off. */
export function parseOrderTemplates(
  raw: string | null | undefined,
): Map<string, string> {
  const languages = new Map<string, string>();
  if (!raw?.trim()) return languages;
  for (const entry of raw.split(",")) {
    const parts = entry.trim().split(":");
    const [name, language] = parts;
    if (
      parts.length !== 2 || !TEMPLATE_NAMES.has(name) ||
      !LANGUAGES.has(language) || languages.has(name)
    ) {
      console.error("[order-templates] WHATSAPP_ORDER_TEMPLATES is invalid");
      return new Map();
    }
    languages.set(name, language);
  }
  return languages;
}

/** WhatsApp refuses parameters with line breaks, tabs or long runs of spaces. */
export function templateParameter(value: unknown): string | null {
  if (typeof value !== "string") return null;
  const text = value.replace(/[\s\p{Cc}]+/gu, " ").trim();
  if (!text) return null;
  const characters = Array.from(text);
  return characters.length <= MAX_PARAMETER_LENGTH
    ? text
    : `${characters.slice(0, MAX_PARAMETER_LENGTH - 1).join("").trimEnd()}…`;
}

export function buildOrderTemplate(
  notice: string,
  languages: ReadonlyMap<string, string>,
  facts: { customer?: unknown; order_number?: unknown },
): OrderTemplateMessage | null {
  const rule = NOTICES.get(notice);
  const language = rule && languages.get(rule.template);
  if (!rule || !language) return null;
  const customer = templateParameter(facts.customer);
  const orderNumber = templateParameter(facts.order_number);
  // A shortened order number would name a different order, so send nothing.
  if (!customer || !orderNumber || orderNumber.endsWith("…")) return null;
  return {
    name: rule.template,
    language,
    parameters: rule.parameters({ customer, orderNumber }),
  };
}

export function click2ApiTemplateContent(message: OrderTemplateMessage) {
  return {
    type: "template",
    template: {
      name: message.name,
      language: { code: message.language },
      components: [{
        type: "body",
        parameters: message.parameters.map((text) => ({ type: "text", text })),
      }],
    },
  };
}

type Row = Record<string, unknown>;
type Reply = {
  data: Row | null;
  error: { message: string; code?: string } | null;
};
type Query = PromiseLike<Reply> & {
  select(columns: string): Query;
  insert(row: Row): Query;
  update(row: Row): Query;
  eq(column: string, value: unknown): Query;
  maybeSingle(): PromiseLike<Reply>;
};
type TemplateClient = {
  from(table: string): Query;
  rpc(name: string, args: Row): PromiseLike<Reply>;
};

type Claim =
  | { claimed: true; id: string; workerId: string }
  | { claimed: false; alreadySent: boolean };

/**
 * The outbox row makes each order notice go out once. Only a definite refusal
 * ("failed") may be tried again; any other state is left for a person.
 */
async function claimNotice(
  admin: TemplateClient,
  notice: string,
  orderId: string,
  phone: string,
  message: OrderTemplateMessage,
): Promise<Claim> {
  const now = new Date().toISOString();
  const workerId = `notify-event:${crypto.randomUUID()}`;
  const key = `wa_order_template:${notice}:${orderId}`;
  const lease = {
    recipient_phone: phone,
    message_body: JSON.stringify(message),
    status: "processing",
    locked_at: now,
    locked_by: workerId,
    last_attempt_at: now,
    updated_at: now,
  };
  const inserted = await admin.from("notification_outbox").insert({
    ...lease,
    source_application: SOURCE_APPLICATION,
    event_type: notice,
    channel: "whatsapp",
    idempotency_key: key,
    priority: "normal",
    event_id: orderId,
    attempt_count: 1,
    max_attempts: MAX_ATTEMPTS,
  }).select("id").maybeSingle();
  if (!inserted.error && inserted.data) {
    return { claimed: true, id: String(inserted.data.id), workerId };
  }
  if (inserted.error?.code !== "23505") {
    throw new Error(inserted.error?.message ?? "outbox_insert_failed");
  }

  const { data: existing, error } = await admin.from("notification_outbox")
    .select("id,status,attempt_count,max_attempts")
    .eq("source_application", SOURCE_APPLICATION)
    .eq("idempotency_key", key)
    .maybeSingle();
  if (error || !existing) {
    throw new Error(error?.message ?? "outbox_lookup_failed");
  }
  const attempts = Number(existing.attempt_count);
  if (
    existing.status !== "failed" || !(attempts < Number(existing.max_attempts))
  ) {
    return { claimed: false, alreadySent: existing.status === "sent" };
  }
  const retried = await admin.from("notification_outbox")
    .update({ ...lease, attempt_count: attempts + 1 })
    .eq("id", existing.id)
    .eq("status", "failed")
    .eq("attempt_count", attempts)
    .select("id")
    .maybeSingle();
  if (retried.error) throw new Error(retried.error.message);
  return retried.data
    ? { claimed: true, id: String(existing.id), workerId }
    : { claimed: false, alreadySent: false };
}

async function recordOutcome(
  admin: TemplateClient,
  claim: { id: string; workerId: string },
  result: TemplateSendResult,
) {
  const now = new Date().toISOString();
  const status = result.ok
    ? "sent"
    : result.acceptanceUnknown
    ? "quarantined"
    : "failed";
  const { data, error } = await admin.from("notification_outbox").update({
    status,
    sent_at: result.ok ? now : null,
    provider_message_id: result.messageId ?? null,
    error_log: result.ok ? null : safeProviderMessage(result.error),
    locked_at: null,
    locked_by: null,
    updated_at: now,
  })
    .eq("id", claim.id)
    .eq("status", "processing")
    .eq("locked_by", claim.workerId)
    .select("id")
    .maybeSingle();
  if (error || !data) {
    // The row stays "processing", which is never sent again.
    console.error("[order-templates] outcome was not recorded", claim.id);
  }
}

const refused = (error: string): TemplateSendResult => ({
  ok: false,
  provider: "whatsapp",
  error,
});

/**
 * PostgreSQL reads several spellings of one UUID as the same order, but the
 * outbox key is text. Only the canonical spelling is accepted, so one order
 * cannot get the same notice twice.
 */
const CANONICAL_UUID =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

/**
 * Sends one order notice. The caller supplies only the order and the notice;
 * Core decides whether the event is proven, who may receive it and the facts
 * in it. An open or closed 24-hour window allows a template; an opt-out or an
 * unreadable policy never does.
 */
export async function sendOrderNotice(input: {
  admin: unknown;
  languages: ReadonlyMap<string, string>;
  notice: string;
  orderId: string;
  sendBlock: (phone: string) => Promise<string | null>;
  send: (
    phone: string,
    content: ReturnType<typeof click2ApiTemplateContent>,
  ) => Promise<TemplateSendResult>;
}): Promise<TemplateSendResult> {
  const { languages, notice, orderId } = input;
  const rule = NOTICES.get(notice);
  if (!rule || !CANONICAL_UUID.test(orderId)) {
    return refused("WA_ORDER_NOTICE_INVALID");
  }
  if (!languages.has(rule.template)) return refused("WA_NOTICE_SWITCHED_OFF");

  const admin = input.admin as TemplateClient;
  const { data: target, error } = await admin.rpc(
    "whatsapp_order_notice_target_v1",
    { p_order_id: orderId, p_notice: notice },
  );
  if (error || !target) return refused("WA_NOTICE_TARGET_UNAVAILABLE");
  if (typeof target.phone !== "string") {
    return refused(
      typeof target.reason === "string"
        ? target.reason
        : "WA_NOTICE_TARGET_UNAVAILABLE",
    );
  }
  const phone = target.phone;
  const message = buildOrderTemplate(notice, languages, target);
  if (!message) return refused("WA_NOTICE_FACTS_INVALID");

  const block = await input.sendBlock(phone);
  if (block && block !== "WA_SERVICE_WINDOW_CLOSED") return refused(block);

  let claim: Claim;
  try {
    claim = await claimNotice(admin, notice, orderId, phone, message);
  } catch (error) {
    console.error("[order-templates] claim failed", safeProviderMessage(error));
    return refused("WA_NOTICE_CLAIM_FAILED");
  }
  if (!claim.claimed) {
    return claim.alreadySent
      ? { ok: true, provider: "whatsapp" }
      : refused("WA_NOTICE_NOT_RESENT");
  }
  const result = await input.send(phone, click2ApiTemplateContent(message));
  await recordOutcome(admin, claim, result);
  return result;
}
