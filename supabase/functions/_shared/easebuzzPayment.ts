// Live Easebuzz checkout for Buyer orders. Fails closed unless EASEBUZZ_ENABLED=true on the production project with a
// merchant key and salt. Amounts come only from Core; a payment counts only after a signed Easebuzz response.
import { isPaymentIdempotencyKey } from "./paymentProviderSessionContract.ts";

type PaymentEnvironment = (name: string) => string | undefined;
export const LIVE_PROJECT_URL = "https://tcxvcatsqqertcnycuop.supabase.co";
const checkout = "https://pay.easebuzz.in";
const udfs = Array.from({ length: 10 }, (_, i) => `udf${i + 1}`);
const signedFields = ["key", "txnid", "amount", "productinfo", "firstname", "email", ...udfs];
const uuid = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/;
const accessKey = /^[a-f0-9]{64}$/;
const emailShape = /^[^\s|@]+@[^\s|@]+\.[^\s|@]+$/;
// Easebuzz statuses that end a transaction without money. Anything else (e.g. pending) leaves the intent open.
const failedStatuses = new Set(["failure", "userCancelled", "dropped", "bounced"]);

const json = (status: number, body: object) =>
  Response.json(body, { status, headers: { "Cache-Control": "no-store" } });
const unavailable = () => json(503, { error: "payment_unavailable" });

async function sha512(fields: string[]) {
  const hash = await crypto.subtle.digest("SHA-512", new TextEncoder().encode(fields.join("|")));
  return Array.from(new Uint8Array(hash), (b) => b.toString(16).padStart(2, "0")).join("");
}

function equalHash(expected: string, provided: string) {
  if (!/^[a-f0-9]{128}$/.test(provided)) return false;
  let diff = 0;
  for (let i = 0; i < expected.length; i++) diff |= expected.charCodeAt(i) ^ provided.charCodeAt(i);
  return diff === 0;
}

async function readBounded(request: Request, limit: number): Promise<string | null> {
  const reader = request.body?.getReader();
  if (!reader) return "";
  const decoder = new TextDecoder();
  let raw = "";
  let bytes = 0;
  for (let part = await reader.read(); !part.done; part = await reader.read()) {
    bytes += part.value.length;
    if (bytes > limit) {
      await reader.cancel();
      return null;
    }
    raw += decoder.decode(part.value, { stream: true });
  }
  return raw + decoder.decode();
}

/** The browser return and the dashboard webhook post the same fields, form encoded or as JSON. */
function receiptFields(raw: string, contentType: string): URLSearchParams | null {
  if (contentType.startsWith("application/x-www-form-urlencoded")) {
    const fields = new URLSearchParams(raw);
    return new Set(fields.keys()).size === [...fields.keys()].length ? fields : null;
  }
  if (!contentType.startsWith("application/json")) return null;
  try {
    const data = JSON.parse(raw);
    if (!data || typeof data !== "object" || Array.isArray(data)) return null;
    const fields = new URLSearchParams();
    for (const [name, value] of Object.entries(data)) {
      if (typeof value === "string" || typeof value === "number") fields.set(name, String(value));
    }
    return fields;
  } catch {
    return null;
  }
}

export async function handleEasebuzzPayment(request: Request, env: PaymentEnvironment, send: typeof fetch) {
  if (request.method !== "POST") return json(405, { error: "method_not_allowed" });
  const isCallback = new URL(request.url).pathname.endsWith("/payment-provider-create-session/callback");
  // Callbacks authenticate through the signed Easebuzz response, not a buyer bearer.
  const bearer = isCallback ? "" : request.headers.get("authorization") ?? "";
  if (!isCallback && !/^Bearer [^\s]+$/i.test(bearer)) return json(401, { error: "unauthenticated" });

  const base = env("SUPABASE_URL");
  const anon = env("SUPABASE_ANON_KEY");
  const service = env("SUPABASE_SERVICE_ROLE_KEY");
  const key = env("EASEBUZZ_MERCHANT_KEY");
  const salt = env("EASEBUZZ_SALT");
  if (base !== LIVE_PROJECT_URL || !anon || !service) return unavailable();
  if (!key || !salt || /[|\r\n]/.test(key + salt)) return unavailable();
  // A payment already started must still be recorded after the switch is turned off, so the flag gates new ones only.
  if (!isCallback && env("EASEBUZZ_ENABLED") !== "true") return unavailable();

  const call = (url: string, init: RequestInit) =>
    send(url, { ...init, redirect: "error", signal: AbortSignal.timeout(8_000) });
  const serviceHeaders = { apikey: service, authorization: `Bearer ${service}`, "content-type": "application/json" };
  const buyerHeaders = { apikey: anon, authorization: bearer, "content-type": "application/json" };
  const rpc = (name: string, data: object, headers: Record<string, string>) =>
    call(`${base}/rest/v1/rpc/${name}`, { method: "POST", headers, body: JSON.stringify(data) });
  const apply = (intent: string, type: string, paymentId: string | null, amount: number, payload: object) =>
    rpc("apply_easebuzz_payment_result_v1", {
      p_intent_id: intent, p_event_type: type, p_provider_payment_id: paymentId,
      p_provider_amount: amount, p_payload: payload,
    }, serviceHeaders);

  try {
    const raw = await readBounded(request, 16_384);
    if (raw === null) return json(413, { error: "payload_too_large" });

    if (isCallback) {
      const fields = receiptFields(raw, request.headers.get("content-type") ?? "");
      if (!fields || signedFields.some((name) => fields.get(name)?.includes("|")) || fields.get("key") !== key) {
        return json(403, { error: "invalid_receipt" });
      }
      const status = fields.get("status") ?? "";
      const expected = await sha512([salt, status,
        ...[...signedFields].reverse().map((name) => fields.get(name) ?? "")]);
      if (!equalHash(expected, fields.get("hash") ?? "")) return json(403, { error: "invalid_receipt" });
      const intent = fields.get("txnid") ?? "";
      const amount = Number(fields.get("amount"));
      if (!uuid.test(intent) || !Number.isFinite(amount) || amount <= 0) return json(400, { error: "invalid_receipt" });
      const type = status === "success" ? "payment_success" : failedStatuses.has(status) ? "payment_failed" : null;
      if (!type) return json(200, { ok: true, state: "pending" });
      // Only non-personal provider fields are kept as evidence.
      const evidence = Object.fromEntries(["txnid", "amount", "status", "easepayid", "mode", "bank_ref_num", "addedon"]
        .flatMap((name) => fields.has(name) ? [[name, fields.get(name)]] : []));
      const result = await apply(intent, type, fields.get("easepayid"), amount, evidence);
      // A non-200 makes Easebuzz deliver again.
      return result.ok ? json(200, { ok: true, message: "You can return to the Oasis app." }) : unavailable();
    }

    let data;
    try { data = JSON.parse(raw); } catch { return json(400, { error: "invalid_request" }); }
    const purpose = data?.payment_purpose;
    if (!data || !uuid.test(data.order_id ?? "") || !uuid.test(data.pi_id ?? "") ||
        !uuid.test(data.commercial_version_id ?? "") || !["advance", "balance", "final_payment"].includes(purpose) ||
        !isPaymentIdempotencyKey(data.idempotency_key) || typeof data.correlation_id !== "string" ||
        !data.correlation_id.trim() || data.correlation_id.length > 200) {
      return json(400, { error: "invalid_request" });
    }

    const identity = await call(`${base}/auth/v1/user`, { headers: { apikey: anon, authorization: bearer } });
    if (identity.status === 401 || identity.status === 403) return json(401, { error: "unauthenticated" });
    if (!identity.ok) return unavailable();
    const user = await identity.json();
    if (!uuid.test(user.id ?? "")) return json(401, { error: "unauthenticated" });

    const profileRead = await call(
      `${base}/rest/v1/profiles?id=eq.${user.id}&select=full_name,email,mobile_number`,
      { headers: buyerHeaders },
    );
    if (!profileRead.ok) return unavailable();
    const profile = (await profileRead.json())[0] ?? {};
    const email = [profile.email, user.email, env("EASEBUZZ_RECEIPT_EMAIL")]
      .find((value) => typeof value === "string" && emailShape.test(value));
    const phone = [profile.mobile_number, user.phone]
      .map((value) => String(value ?? "").replace(/\D/g, "").slice(-10))
      .find((value) => /^[6-9]\d{9}$/.test(value));
    if (!email || !phone) return json(409, { error: "payment_contact_missing" });
    const firstname = String(profile.full_name ?? "").replace(/[^a-zA-Z0-9 .-]/g, "").trim().slice(0, 100) || "Buyer";

    // Core derives the amount and enforces company scope under the buyer's own token.
    const created = await rpc("create_payment_gateway_payable_intent_v1", {
      p_order_id: data.order_id, p_pi_id: data.pi_id, p_commercial_version_id: data.commercial_version_id,
      p_payment_purpose: purpose, p_provider_code: "generic", p_correlation_id: data.correlation_id,
      p_idempotency_key: data.idempotency_key,
    }, buyerHeaders);
    if (!created.ok) return json(created.status >= 500 ? 503 : 409, { error: "payment_not_available_for_order" });
    const intentRow = (await created.json())?.[0];
    const intent = intentRow?.intent_id ?? "";
    const amount = Number(intentRow?.canonical_amount);
    if (!uuid.test(intent) || !(amount >= 1)) return unavailable();
    const session = (access: string) => json(200, {
      intent_id: intent, provider_order_id: intent, checkout_url: `${checkout}/pay/${access}`,
      amount_minor: Math.round(amount * 100), currency: "INR", canonical_status: "pending",
      payment_success_requires_server_verification: true,
    });

    if (intentRow.already_created) {
      const statusRead = await rpc("get_payment_gateway_payable_status_v1", { p_intent_id: intent }, buyerHeaders);
      if (!statusRead.ok) return unavailable();
      const current = await statusRead.json();
      if (!["created", "pending"].includes(current?.status) || !(Date.parse(current?.expires_at) > Date.now())) {
        return json(409, { error: "payment_session_closed" });
      }
      const events = await call(
        `${base}/rest/v1/payment_gateway_provider_events?intent_id=eq.${intent}&event_type=eq.order_created&select=payload`,
        { headers: serviceHeaders },
      );
      if (!events.ok) return unavailable();
      const saved = (await events.json())[0]?.payload?.access_key;
      if (saved !== undefined) return accessKey.test(saved) ? session(saved) : unavailable();
    }

    const callback = `${base}/functions/v1/payment-provider-create-session/callback`;
    const fields = new URLSearchParams({
      key, txnid: intent, amount: amount.toFixed(2), productinfo: "Oasis Baklawa order",
      firstname, email, phone, surl: callback, furl: callback,
    });
    fields.set("hash", await sha512([...signedFields.map((field) => fields.get(field) ?? ""), salt]));
    const provider = await call(`${checkout}/payment/initiateLink`, {
      method: "POST", headers: { "content-type": "application/x-www-form-urlencoded" }, body: fields,
    });
    if (!provider.ok) return unavailable();
    const result = await provider.json();
    if (result.status !== 1 || typeof result.data !== "string" || !accessKey.test(result.data)) return unavailable();
    const recorded = await apply(intent, "order_created", null, amount, { txnid: intent, access_key: result.data });
    return recorded.ok ? session(result.data) : unavailable();
  } catch {
    return unavailable();
  }
}
