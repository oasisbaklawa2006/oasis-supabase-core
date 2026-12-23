/**
 * Approved WhatsApp templates for order notices to customers whose 24-hour
 * service window is closed. Off unless WHATSAPP_ORDER_TEMPLATES names a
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

type OrderFacts = { orderNumber: string; status: string; customer: string };

type TemplateRule = {
  template: string;
  /** Order statuses in which the template's wording is still true. */
  statuses: readonly string[];
  parameters: (facts: OrderFacts) => string[];
};

const RULES: Readonly<Record<string, TemplateRule>> = {
  // "Hi {{1}}, We're getting your order {{2}} ready and will let you know..."
  order_confirmed: {
    template: "order_confirmed",
    statuses: [
      "approved",
      "manufacturing",
      "in_production",
      "partial_ready",
      "packing",
      "assembled",
      "packed_ready",
    ],
    parameters: (facts) => [facts.customer, facts.orderNumber],
  },
  // "Hi {{1}}, Your order {{2}} has been shipped and is on the way."
  order_dispatched: {
    template: "order_shipped",
    statuses: ["dispatched"],
    parameters: (facts) => [facts.customer, facts.orderNumber],
  },
  // "Hi {{1}}, Your {{2}} has been delivered. Thank you for shopping with us."
  order_delivered: {
    template: "order_delivered",
    statuses: ["delivered"],
    parameters: (facts) => [facts.customer, `order ${facts.orderNumber}`],
  },
};

const TEMPLATE_NAMES = new Set(
  Object.values(RULES).map((rule) => rule.template),
);
const LANGUAGE = /^[a-z]{2}(_[A-Z]{2})?$/;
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
    const [name, language, ...rest] = entry.trim().split(":");
    if (
      rest.length > 0 || !TEMPLATE_NAMES.has(name) ||
      !LANGUAGE.test(language ?? "") || languages.has(name)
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
  event: string,
  languages: ReadonlyMap<string, string>,
  order: { order_number?: unknown; status?: unknown },
  customerName: unknown,
): OrderTemplateMessage | null {
  const rule = Object.hasOwn(RULES, event) ? RULES[event] : undefined;
  const language = rule && languages.get(rule.template);
  if (!rule || !language) return null;
  const orderNumber = templateParameter(order.order_number);
  const customer = templateParameter(customerName);
  const status = typeof order.status === "string" ? order.status : "";
  // A shortened order number would name a different order, so send nothing.
  if (!orderNumber || orderNumber.endsWith("…") || !customer) return null;
  if (!rule.statuses.includes(status)) return null;
  return {
    name: rule.template,
    language,
    parameters: rule.parameters({ orderNumber, status, customer }),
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
type TemplateClient = { from(table: string): Query };

type Claim =
  | { claimed: true; id: string; workerId: string }
  | { claimed: false; alreadySent: boolean };

/**
 * The outbox row makes each order notice go out once. Only a definite refusal
 * ("failed") may be tried again; any other state is left for a person.
 */
async function claimNotice(
  admin: TemplateClient,
  event: string,
  orderId: string,
  phone: string,
  message: OrderTemplateMessage,
): Promise<Claim> {
  const now = new Date().toISOString();
  const workerId = `notify-event:${crypto.randomUUID()}`;
  const key = `wa_order_template:${event}:${orderId}`;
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
    event_type: event,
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

/**
 * Sends the approved template for an order notice, using only the order and
 * company records. Returns null when no template applies, so the caller keeps
 * its original refusal. Call it only for the order's own customer and only
 * when the send policy refused because the service window is closed.
 */
export async function sendOrderTemplate(input: {
  admin: unknown;
  languages: ReadonlyMap<string, string>;
  event: string;
  orderId: string | null;
  companyId: string | null;
  phone: string;
  send: (
    content: ReturnType<typeof click2ApiTemplateContent>,
  ) => Promise<TemplateSendResult>;
}): Promise<TemplateSendResult | null> {
  const { languages, event, orderId, companyId, phone, send } = input;
  if (languages.size === 0 || !orderId || !companyId) return null;
  const admin = input.admin as TemplateClient;
  const { data: order, error: orderError } = await admin.from("orders")
    .select("id,company_id,order_number,status").eq("id", orderId)
    .maybeSingle();
  // The caller may name any company, so the order must belong to it.
  if (orderError || !order || order.company_id !== companyId) return null;
  const { data: company, error: companyError } = await admin.from("companies")
    .select("business_name").eq("id", companyId).maybeSingle();
  if (companyError || !company) return null;
  const message = buildOrderTemplate(
    event,
    languages,
    order,
    company.business_name,
  );
  if (!message) return null;

  let claim: Claim;
  try {
    claim = await claimNotice(admin, event, String(order.id), phone, message);
  } catch (error) {
    console.error("[order-templates] claim failed", safeProviderMessage(error));
    return {
      ok: false,
      provider: "whatsapp",
      error: "WA_TEMPLATE_CLAIM_FAILED",
    };
  }
  if (!claim.claimed) {
    return {
      ok: claim.alreadySent,
      provider: "whatsapp",
      error: claim.alreadySent ? undefined : "WA_TEMPLATE_NOT_RESENT",
    };
  }
  const result = await send(click2ApiTemplateContent(message));
  await recordOutcome(admin, claim, result);
  return result;
}
