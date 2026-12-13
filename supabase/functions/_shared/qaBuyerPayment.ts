import { isPaymentIdempotencyKey } from "./paymentProviderSessionContract.ts";

type PaymentEnvironment = (name: string) => string | undefined;
const qa = "https://skhpmltfjgqitntkmclb.supabase.co";
const callback = qa + "/functions/v1/payment-provider-create-session/callback";
const sandbox = "https://testpay.easebuzz.in";
const signedFields = ["key", "txnid", "amount", "productinfo", "firstname", "email",
  ...Array.from({ length: 10 }, (_, i) => `udf${i + 1}`)];
const uuid = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/;
const access = /^[a-f0-9]{64}$/;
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

// Parse only after verifying the signature over the original provider fields.
// Bound the whole part as before; scale integer rupees and right-pad fractional paise.
function readAsciiDigits(value: string, maxDigits: number): number | null {
  if (value.length === 0 || value.length > maxDigits) return null;
  let result = 0;
  for (const char of value) {
    const digit = char.charCodeAt(0) - 48;
    if (digit < 0 || digit > 9) return null;
    result = result * 10 + digit;
  }
  return result;
}

function parseReceiptAmountMinor(amount: string): number | null {
  if (amount.length > 16) return null;
  const point = amount.indexOf(".");
  const rupees = readAsciiDigits(point < 0 ? amount : amount.slice(0, point), 13);
  if (rupees === null) return null;
  if (point < 0) return rupees * 100;
  const fraction = amount.slice(point + 1);
  const digits = readAsciiDigits(fraction, 2);
  if (digits === null) return null;
  // Thirteen rupee digits and two paise digits always fit a safe integer.
  return rupees * 100 + digits * (fraction.length === 1 ? 10 : 1);
}

export async function handleQaPayment(request: Request, env: PaymentEnvironment, send: typeof fetch) {
  if (request.method !== "POST") return json(405, { error: "method_not_allowed" });
  const isCallback = new URL(request.url).pathname.endsWith("/payment-provider-create-session/callback");
  // Callbacks authenticate via the signed provider receipt, not a buyer bearer.
  const bearer = isCallback ? "" : request.headers.get("authorization");
  if (bearer === null || (!isCallback && !/^Bearer [^\s]+$/i.test(bearer))) {
    return json(401, { error: "unauthenticated" });
  }

  const anon = env("SUPABASE_ANON_KEY");
  const service = env("SUPABASE_SERVICE_ROLE_KEY");
  if (env("SUPABASE_URL") !== qa || !anon || !service) return unavailable();
  const requestTo = (url: string, init: RequestInit) =>
    send(url, { ...init, redirect: "error", signal: AbortSignal.timeout(8_000) });
  const rpc = (name: string, data: object, token: string, key: string) =>
    requestTo(`${qa}/rest/v1/rpc/${name}`, {
      method: "POST", body: JSON.stringify(data),
      headers: { apikey: key, authorization: token, "content-type": "application/json" },
    });
  const serviceBearer = `Bearer ${service}`;
  try {
    let company: string | undefined;
    if (!isCallback) {
      const identity = await requestTo(qa + "/auth/v1/user", { headers: { apikey: anon, authorization: bearer } });
      if (identity.status === 401 || identity.status === 403) return json(401, { error: "unauthenticated" });
      if (!identity.ok) return unavailable();
      if (!uuid.test((await identity.json()).id ?? "")) return json(401, { error: "unauthenticated" });
      const eligible = await rpc("qa_buyer_payment_company_v1", {}, bearer, anon);
      if (!eligible.ok) return unavailable();
      company = await eligible.json();
      if (!company || !uuid.test(company)) return json(403, { error: "forbidden" });
    }

    const key = env("QA_EASEBUZZ_MERCHANT_KEY");
    const salt = env("QA_EASEBUZZ_SALT");
    if (env("QA_EASEBUZZ_ENABLED") !== "true" || !key || !salt || /[|\r\n]/.test(key + salt)) return unavailable();

    const reader = request.body?.getReader();
    let raw = "";
    if (!reader) return json(400, { error: "invalid_request" });
    const decoder = new TextDecoder();
    let bytes = 0;
    for (let part = await reader.read(); !part.done; part = await reader.read()) {
      bytes += part.value.length;
      if (bytes > 16_384) {
        await reader.cancel();
        return json(413, { error: "payload_too_large" });
      }
      raw += decoder.decode(part.value, { stream: true });
    }
    raw += decoder.decode();

    if (isCallback) {
      if (!request.headers.get("content-type")?.startsWith("application/x-www-form-urlencoded")) {
        return json(400, { error: "invalid_receipt" });
      }
      const fields = new URLSearchParams(raw);
      if (new Set(fields.keys()).size !== [...fields.keys()].length ||
          signedFields.some((name) => fields.get(name)?.includes("|")) ||
          fields.get("key") !== key || fields.get("status") !== "success") return json(403, { error: "invalid_receipt" });
      const expected = await sha512([salt, "success",
        ...[...signedFields].reverse().map((name) => fields.get(name) ?? "")]);
      if (!equalHash(expected, fields.get("hash") ?? "")) return json(403, { error: "invalid_receipt" });
      const id = fields.get("txnid") ?? "";
      const amountMinor = parseReceiptAmountMinor(fields.get("amount") ?? "");
      if (!uuid.test(id) || amountMinor === null) return json(400, { error: "invalid_receipt" });
      const result = await rpc("reconcile_qa_buyer_payment_v1",
        { p_session_id: id, p_amount_minor: amountMinor, p_provider_payment_id: id },
        serviceBearer, service);
      return result.ok ? json(200, { ok: true }) : unavailable();
    }

    let data;
    try { data = JSON.parse(raw); } catch { return json(400, { error: "invalid_request" }); }
    if (!data || typeof data !== "object" || !uuid.test(data.order_id ?? "") ||
        !/^[a-f0-9]{32}$/.test(data.quote_fingerprint ?? "") ||
        !isPaymentIdempotencyKey(request.headers.get("idempotency-key"))) return json(400, { error: "invalid_request" });
    // A dedicated sandbox contact keeps real buyer details out of the provider test environment.
    const email = env("QA_EASEBUZZ_FIXTURE_EMAIL");
    const phone = env("QA_EASEBUZZ_FIXTURE_PHONE");
    if (!email || !/^[^\s|@]+@[^\s|@]+\.[^\s|@]+$/.test(email) || !phone || !/^[6-9]\d{9}$/.test(phone)) return unavailable();

    const reservation = await rpc("reserve_qa_buyer_payment_v1", {
      p_company_id: company, p_order_id: data.order_id, p_key: request.headers.get("idempotency-key"),
      p_fingerprint: data.quote_fingerprint,
    }, serviceBearer, service);
    if (reservation.status === 403) return json(403, { error: "forbidden" });
    if (reservation.status === 400 || reservation.status === 409) return json(409, { error: "payment_quote_or_session_conflict" });
    if (!reservation.ok) return unavailable();
    const session = await reservation.json();
    if (!uuid.test(session.id ?? "") || !Number.isSafeInteger(session.amount_minor) || session.amount_minor <= 0 ||
        !(Date.parse(session.expires_at) > Date.now())) return unavailable();

    if (!session.created) {
      return access.test(session.provider_session_id ?? "")
        ? json(200, { session_id: session.id, checkout_url: `${sandbox}/pay/${session.provider_session_id}`, expires_at: session.expires_at })
        : unavailable();
    }
    const fields = new URLSearchParams({
      key, txnid: session.id, amount: (session.amount_minor / 100).toFixed(2),
      productinfo: "Oasis QA Buyer Advance", firstname: "Oasis QA", email, phone, surl: callback, furl: callback,
    });
    fields.set("hash", await sha512([...signedFields.map((field) => fields.get(field) ?? ""), salt]));
    if (Date.parse(session.expires_at) <= Date.now()) return unavailable();
    const provider = await requestTo(sandbox + "/payment/initiateLink", {
      method: "POST", headers: { "content-type": "application/x-www-form-urlencoded" }, body: fields,
    });
    if (!provider.ok) return unavailable();
    const result = await provider.json();
    if (result.status !== 1 || typeof result.data !== "string" || !access.test(result.data)) return unavailable();
    const saved = await requestTo(`${qa}/rest/v1/qa_buyer_payment_sessions?id=eq.${session.id}&provider_session_id=is.null&select=id`, {
      method: "PATCH", body: JSON.stringify({ provider_session_id: result.data }),
      headers: { apikey: service, authorization: serviceBearer, "content-type": "application/json", prefer: "return=representation" },
    });
    if (!saved.ok || (await saved.json()).length !== 1 || Date.parse(session.expires_at) <= Date.now()) return unavailable();
    return json(200, { session_id: session.id, checkout_url: `${sandbox}/pay/${result.data}`, expires_at: session.expires_at });
  } catch {
    return unavailable();
  }
}
