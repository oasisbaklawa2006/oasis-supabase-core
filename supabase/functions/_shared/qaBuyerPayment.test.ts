import { handleQaPayment } from "./qaBuyerPayment.ts";

const id = "11111111-1111-4111-8111-111111111111";
const qa = "https://skhpmltfjgqitntkmclb.supabase.co";
const url = qa + "/functions/v1/payment-provider-create-session";
const env: Record<string, string> = {
  SUPABASE_URL: qa, SUPABASE_ANON_KEY: "test-anon", SUPABASE_SERVICE_ROLE_KEY: "test-service",
  QA_EASEBUZZ_ENABLED: "true", QA_EASEBUZZ_MERCHANT_KEY: "fixture-key", QA_EASEBUZZ_SALT: "fixture-salt",
  QA_EASEBUZZ_FIXTURE_EMAIL: "fixture@example.com", QA_EASEBUZZ_FIXTURE_PHONE: "9900000000",
};
const request = () => new Request(url, {
  method: "POST",
  headers: { Authorization: "Bearer buyer-token", "idempotency-key": "test-checkout-0001" },
  body: JSON.stringify({ order_id: id, quote_fingerprint: "a".repeat(32) }),
});
function expect(value: unknown, expected: unknown) {
  if (value !== expected) throw new Error(`Expected ${expected}, got ${value}`);
}

Deno.test("rejects missing auth and refuses non-QA targets before network", async () => {
  const never = () => Promise.reject(new Error("unexpected request"));
  expect((await handleQaPayment(new Request(url, { method: "POST" }), (k) => env[k], never)).status, 401);
  expect((await handleQaPayment(request(), (k) => k === "SUPABASE_URL" ? "https://other.invalid" : env[k], never)).status, 503);
});

Deno.test("authenticated ineligible buyer cannot reserve a session", async () => {
  let requests = 0;
  const send: typeof fetch = async () => Response.json(requests++ === 0 ? { id } : null);
  expect((await handleQaPayment(request(), (k) => env[k], send)).status, 403);
  expect(requests, 2);
});

Deno.test("retry returns the stored sandbox URL and does not call the provider", async () => {
  let requests = 0;
  const expires_at = new Date(Date.now() + 60_000).toISOString();
  const send: typeof fetch = async (target) => {
    if (!String(target).startsWith(qa)) throw new Error("unexpected provider request");
    const results = [{ id }, id, { id, expires_at, amount_minor: 500,
      created: false, provider_session_id: "a".repeat(64) }];
    return Response.json(results[requests++]);
  };
  const result = await handleQaPayment(request(), (k) => env[k], send);
  expect(result.status, 200);
  expect(requests, 3);
  expect((await result.json()).checkout_url, "https://testpay.easebuzz.in/pay/" + "a".repeat(64));
});

Deno.test("unsigned callback never invokes reconciliation", async () => {
  let requests = 0;
  const send: typeof fetch = async () => { requests++; return Response.json({ ok: true }); };
  const response = await handleQaPayment(new Request(url + "/callback", {
    method: "POST", body: new URLSearchParams({ key: env.QA_EASEBUZZ_MERCHANT_KEY, txnid: id, amount: "5.00", status: "success" }),
  }), (k) => env[k], send);
  expect(response.status, 403);
  expect(requests, 0);
});

Deno.test("signed callback binds the submitted amount and transaction ID", async () => {
  const fields = new URLSearchParams({ key: env.QA_EASEBUZZ_MERCHANT_KEY, txnid: id, amount: "5.00", status: "success",
    firstname: "Oasis QA", email: env.QA_EASEBUZZ_FIXTURE_EMAIL, productinfo: "Oasis QA Buyer Advance" });
  const sequence = [env.QA_EASEBUZZ_SALT, "success", ...Array(10).fill(""), fields.get("email"),
    fields.get("firstname"), fields.get("productinfo"), fields.get("amount"), id, fields.get("key")].join("|");
  const digest = await crypto.subtle.digest("SHA-512", new TextEncoder().encode(sequence));
  fields.set("hash", Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, "0")).join(""));
  let requests = 0;
  const send: typeof fetch = async (target, init) => {
    expect(String(target), qa + "/rest/v1/rpc/reconcile_qa_buyer_payment_v1");
    const data = JSON.parse(String(init?.body));
    expect(data.p_session_id, id);
    expect(data.p_amount_minor, 500);
    requests++;
    return Response.json(null);
  };
  const result = await handleQaPayment(new Request(url + "/callback", { method: "POST", body: fields }),
    (k) => env[k], send);
  expect(result.status, 200);
  fields.set("amount", "6.00");
  const altered = await handleQaPayment(new Request(url + "/callback", { method: "POST", body: fields }),
    (k) => env[k], send);
  expect(altered.status, 403);
  expect(requests, 1);
});

Deno.test("invalid bearer forms are rejected before any network request", async () => {
  let requests = 0;
  const send: typeof fetch = async () => { requests++; return Response.json(null); };
  for (const authorization of ["", "Basic abc", "Bearer", "Bearer a b"]) {
    const result = await handleQaPayment(new Request(url, {
      method: "POST", headers: { authorization },
    }), (k) => env[k], send);
    expect(result.status, 401);
  }
  expect(requests, 0);
});

Deno.test("oversized body is rejected without reserving payment", async () => {
  let requests = 0;
  const send: typeof fetch = async () => {
    requests++;
    if (requests > 2) throw new Error("unexpected payment request");
    return Response.json(requests === 1 ? { id } : id);
  };
  const result = await handleQaPayment(new Request(url, {
    method: "POST",
    headers: { Authorization: "Bearer buyer-token", "idempotency-key": "test-checkout-0001" },
    body: "x".repeat(16_385),
  }), (k) => env[k], send);
  expect(result.status, 413);
  expect(requests, 2);
});

Deno.test("disabled or absent Easebuzz flag never reserves or reconciles a payment", async () => {
  for (const [flag, credentialsConfigured] of [
    [undefined, false], ["false", false], [undefined, true], ["false", true],
  ] as const) {
    let calls = 0;
    const disabledEnv = (k: string) => k === "QA_EASEBUZZ_ENABLED" ? flag
      : !credentialsConfigured && k.startsWith("QA_EASEBUZZ_") ? undefined : env[k];
    const send: typeof fetch = async (target) => {
      calls++;
      if (String(target) === qa + "/auth/v1/user") return Response.json({ id });
      if (String(target) === qa + "/rest/v1/rpc/qa_buyer_payment_company_v1") return Response.json(id);
      throw new Error("disabled provider made unexpected network call");
    };
    expect((await handleQaPayment(request(), disabledEnv, send)).status, 503);
    expect(calls, 2);
    expect((await handleQaPayment(new Request(url + "/callback", { method: "POST", body: "ignored" }), disabledEnv, send)).status, 503);
    expect(calls, 2);
  }
});

async function signedReceipt(amount: string, txnid = id): Promise<URLSearchParams> {
  const fields = new URLSearchParams({
    key: env.QA_EASEBUZZ_MERCHANT_KEY, txnid, amount, status: "success",
    firstname: "Oasis QA", email: env.QA_EASEBUZZ_FIXTURE_EMAIL, productinfo: "Oasis QA Buyer Advance",
  });
  const sequence = [env.QA_EASEBUZZ_SALT, "success", ...Array(10).fill(""), fields.get("email"),
    fields.get("firstname"), fields.get("productinfo"), amount, txnid, fields.get("key")].join("|");
  const digest = await crypto.subtle.digest("SHA-512", new TextEncoder().encode(sequence));
  fields.set("hash", Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, "0")).join(""));
  return fields;
}

Deno.test("signed whole, one-decimal and two-decimal receipts reconcile exact integer paise", async () => {
  for (const [amount, minor] of [
    ["2000", 200000], ["2000.0", 200000], ["2000.00", 200000],
    ["2000.1", 200010], ["2000.01", 200001], ["0.01", 1],
    ["9999999999999.99", 999999999999999],
  ] as const) {
    let calls = 0;
    const send: typeof fetch = async (target, init) => {
      expect(String(target), qa + "/rest/v1/rpc/reconcile_qa_buyer_payment_v1");
      const data = JSON.parse(String(init?.body));
      expect(data.p_session_id, id);
      expect(data.p_provider_payment_id, id);
      expect(data.p_amount_minor, minor);
      expect(Number.isSafeInteger(data.p_amount_minor), true);
      expect(new Headers(init?.headers).get("authorization"), "Bearer test-service");
      calls++;
      return Response.json(null);
    };
    const result = await handleQaPayment(new Request(url + "/callback", {
      method: "POST", body: await signedReceipt(amount),
    }), (k) => env[k], send);
    expect(result.status, 200);
    expect(calls, 1);
  }
});

Deno.test("signed malformed currency and uppercase session IDs fail before reconciliation", async () => {
  let calls = 0;
  const send: typeof fetch = async () => { calls++; return Response.json(null); };
  for (const amount of ["", "2000.", ".1", "2000.001", "2,000.00", "2e3", "+2000", "-2000",
    " 2000", "2000 ", "2000\n", "2000\r", "10000000000000", "NaN", "Infinity", "２０００"]) {
    const result = await handleQaPayment(new Request(url + "/callback", {
      method: "POST", body: await signedReceipt(amount),
    }), (k) => env[k], send);
    expect(result.status, 400);
  }
  const uppercase = await handleQaPayment(new Request(url + "/callback", {
    method: "POST", body: await signedReceipt("2000.0", "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"),
  }), (k) => env[k], send);
  expect(uppercase.status, 400);
  expect(calls, 0);
});

Deno.test("signed paise mismatch remains rejected by the authoritative reconciliation RPC", async () => {
  let calls = 0;
  const send: typeof fetch = async (target, init) => {
    expect(String(target), qa + "/rest/v1/rpc/reconcile_qa_buyer_payment_v1");
    expect(JSON.parse(String(init?.body)).p_amount_minor, 200001);
    calls++;
    return Response.json({ code: "22023", message: "PAYMENT_RECEIPT_MISMATCH" }, { status: 400 });
  };
  const result = await handleQaPayment(new Request(url + "/callback", {
    method: "POST", body: await signedReceipt("2000.01"),
  }), (k) => env[k], send);
  expect(result.status, 503);
  expect((await result.json()).error, "payment_unavailable");
  expect(calls, 1);
});

Deno.test("equivalent decimal reformatting without re-signing is still rejected", async () => {
  let calls = 0;
  const send: typeof fetch = async () => { calls++; return Response.json(null); };
  const fields = await signedReceipt("2000.00");
  fields.set("amount", "2000.0");
  const result = await handleQaPayment(new Request(url + "/callback", {
    method: "POST", body: fields,
  }), (k) => env[k], send);
  expect(result.status, 403);
  expect(calls, 0);
});
