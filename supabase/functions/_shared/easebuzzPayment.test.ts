import { handleEasebuzzPayment, LIVE_PROJECT_URL } from "./easebuzzPayment.ts";

const intent = "11111111-1111-4111-8111-111111111111";
const user = "22222222-2222-4222-8222-222222222222";
const access = "a".repeat(64);
const values: Record<string, string> = {
  SUPABASE_URL: LIVE_PROJECT_URL, SUPABASE_ANON_KEY: "anon", SUPABASE_SERVICE_ROLE_KEY: "service",
  EASEBUZZ_MERCHANT_KEY: "KEY", EASEBUZZ_SALT: "SALT", EASEBUZZ_ENABLED: "true",
};
const env = (overrides: Record<string, string | undefined> = {}) => (name: string) =>
  name in overrides ? overrides[name] : values[name];

function assert(condition: unknown, message = "assertion failed"): asserts condition {
  if (!condition) throw new Error(message);
}

async function sha512(fields: string[]) {
  const hash = await crypto.subtle.digest("SHA-512", new TextEncoder().encode(fields.join("|")));
  return Array.from(new Uint8Array(hash), (b) => b.toString(16).padStart(2, "0")).join("");
}

function backend(options: { already?: boolean; status?: string; saved?: string; email?: string | null } = {}) {
  const calls: { url: string; body: string }[] = [];
  const send = ((input: string, init: RequestInit = {}) => {
    const url = String(input);
    calls.push({ url, body: init.body ? String(init.body) : "" });
    const reply = (body: unknown) => Promise.resolve(Response.json(body));
    if (url.endsWith("/auth/v1/user")) return reply({ id: user, phone: "919812345678" });
    if (url.includes("/rest/v1/profiles")) {
      return reply([{ full_name: "Asha | Rao", email: options.email === undefined ? "a@buyer.invalid" : options.email }]);
    }
    if (url.endsWith("create_payment_gateway_payable_intent_v1")) {
      return reply([{ intent_id: intent, canonical_amount: 3500, already_created: options.already === true }]);
    }
    if (url.endsWith("get_payment_gateway_payable_status_v1")) {
      return reply({ status: options.status ?? "pending", expires_at: new Date(Date.now() + 60_000).toISOString() });
    }
    if (url.includes("payment_gateway_provider_events")) {
      return reply(options.saved ? [{ payload: { access_key: options.saved } }] : []);
    }
    if (url.endsWith("/payment/initiateLink")) return reply({ status: 1, data: access });
    return reply({ outcome: "recorded" });
  }) as typeof fetch;
  return { calls, send };
}

const create = (authorization = "Bearer buyer") =>
  new Request("https://edge.invalid/functions/v1/payment-provider-create-session", {
    method: "POST",
    headers: { authorization, "content-type": "application/json" },
    body: JSON.stringify({
      order_id: intent, pi_id: intent, commercial_version_id: intent, payment_purpose: "advance",
      correlation_id: "corr-1", idempotency_key: "buyer-key-0000000001", amount: 1,
    }),
  });

async function receipt(status: string, contentType: "form" | "json" = "form", tamper = false) {
  const fields: Record<string, string> = {
    key: "KEY", txnid: intent, amount: "3500.00", productinfo: "Oasis Baklawa order", firstname: "Asha Rao",
    email: "a@buyer.invalid", status, easepayid: "E123", phone: "9812345678",
  };
  fields.hash = await sha512(["SALT", status, ...Array(10).fill(""), fields.email, fields.firstname,
    fields.productinfo, fields.amount, fields.txnid, fields.key]);
  if (tamper) fields.amount = "1.00";
  return new Request("https://edge.invalid/payment-provider-create-session/callback", {
    method: "POST",
    headers: { "content-type": contentType === "form" ? "application/x-www-form-urlencoded" : "application/json" },
    body: contentType === "form" ? new URLSearchParams(fields).toString() : JSON.stringify(fields),
  });
}

Deno.test("switched off or outside production takes no payment", async () => {
  for (const overrides of [{ EASEBUZZ_ENABLED: undefined }, { SUPABASE_URL: "https://other.invalid" }, { EASEBUZZ_SALT: undefined }]) {
    const { calls, send } = backend();
    assert((await handleEasebuzzPayment(create(), env(overrides), send)).status === 503);
    assert(calls.length === 0);
  }
});

Deno.test("a checkout uses Core's amount and returns the live Easebuzz page", async () => {
  const { calls, send } = backend();
  const response = await handleEasebuzzPayment(create(), env(), send);
  const body = await response.json();
  assert(response.status === 200);
  assert(body.checkout_url === `https://pay.easebuzz.in/pay/${access}`);
  assert(body.amount_minor === 350000 && body.canonical_status === "pending");
  const provider = new URLSearchParams(calls.find((c) => c.url.endsWith("/initiateLink"))!.body);
  assert(provider.get("amount") === "3500.00" && provider.get("txnid") === intent);
  assert(provider.get("firstname") === "Asha  Rao" && provider.get("phone") === "9812345678");
  assert(calls.some((c) => c.url.endsWith("apply_easebuzz_payment_result_v1") && c.body.includes("order_created")));
});

Deno.test("a retry reopens the same checkout and a closed intent is refused", async () => {
  const reused = backend({ already: true, saved: access });
  assert((await handleEasebuzzPayment(create(), env(), reused.send)).status === 200);
  assert(!reused.calls.some((c) => c.url.endsWith("/initiateLink")));
  const closed = backend({ already: true, status: "success", saved: access });
  assert((await handleEasebuzzPayment(create(), env(), closed.send)).status === 409);
});

Deno.test("a buyer without an email needs the business receipt address", async () => {
  assert((await handleEasebuzzPayment(create(), env(), backend({ email: null }).send)).status === 409);
  const withFallback = env({ EASEBUZZ_RECEIPT_EMAIL: "accounts@example.invalid" });
  assert((await handleEasebuzzPayment(create(), withFallback, backend({ email: null }).send)).status === 200);
});

Deno.test("only a correctly signed response records a result", async () => {
  const cases: [string, "form" | "json", string][] = [
    ["success", "form", "payment_success"], ["success", "json", "payment_success"], ["userCancelled", "form", "payment_failed"],
  ];
  for (const [status, type, event] of cases) {
    const { calls, send } = backend();
    // Results are still accepted after the switch is turned off.
    const response = await handleEasebuzzPayment(await receipt(status, type), env({ EASEBUZZ_ENABLED: "false" }), send);
    assert(response.status === 200);
    assert(calls.length === 1 && calls[0].body.includes(event) && !calls[0].body.includes("9812345678"));
  }
  const forged = backend();
  assert((await handleEasebuzzPayment(await receipt("success", "form", true), env(), forged.send)).status === 403);
  assert(forged.calls.length === 0);
});
