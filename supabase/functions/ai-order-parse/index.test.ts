import { handleGenieOrderRequest } from "./index.ts";

Deno.test("actual parser handler requires both QA allowlist and company eligibility before Gemini", async () => {
  const qa = "https://skhpmltfjgqitntkmclb.supabase.co";
  const a = "00000000-0000-4000-8000-000000000001";
  const b = "00000000-0000-4000-8000-000000000002";
  const eligible = "00000000-0000-4000-8000-000000000003";
  const company = "00000000-0000-4000-8000-000000000004";
  const expiry = new Date(Date.now() + 1800000).toISOString().replace(
    /\.\d{3}Z$/,
    "Z",
  );
  let target = qa;
  let approved = [a, b];
  let eligibleCompany: string | null = company;
  let authCalls = 0;
  let companyCalls = 0;
  let providerCalls = 0;
  let reservations = 0;
  let reserve = true;
  let providerStatus = 200;
  let providerTimeout = false;
  let revokeDuringProvider = false;
  let accessActive = true;
  let reservationBindingValid = false;
  let reservationFailure = "";
  let throwPolicyRead = false;
  let clockMs = 0;
  let reservationLatencyMs = 0;
  const now = () => clockMs;
  const getEnv = (name: string): string | undefined => {
    if (name === "SUPABASE_URL") return target;
    if (name === "SUPABASE_ANON_KEY") return "synthetic-publishable-fixture";
    if (name === "GENIE_QA_PARSER_ACCESS") {
      if (throwPolicyRead) throw new Error("synthetic policy read failure");
      return accessActive
        ? JSON.stringify({ users: approved, expires_at: expiry })
        : undefined;
    }
    if (name === "GEMINI_API_KEY") return "synthetic-provider-fixture";
    if (name === "SUPABASE_SERVICE_ROLE_KEY") {
      return "synthetic-service-fixture";
    }
    if (name === "GENIE_QA_SMOKE_RUN_ID") return company;
  };
  const fakeFetch: typeof fetch = (input, init) => {
    const url = input instanceof Request ? input.url : String(input);
    if (url === qa + "/auth/v1/user") {
      authCalls += 1;
      return Promise.resolve(Response.json({
        id: eligible,
        aud: "authenticated",
        role: "authenticated",
        app_metadata: {},
        user_metadata: {},
        created_at: "2026-01-01T00:00:00Z",
      }));
    }
    if (url === qa + "/rest/v1/rpc/customer_buyer_eligible_company_id") {
      companyCalls += 1;
      return Promise.resolve(Response.json(eligibleCompany));
    }
    if (url === qa + "/rest/v1/rpc/genie_qa_reserve_parser_request_v1") {
      reservations += 1;
      clockMs += reservationLatencyMs;
      const payload = JSON.parse(String(init?.body));
      reservationBindingValid = payload.p_user_id === eligible &&
        payload.p_company_id === company && payload.p_run_id === company &&
        payload.p_expires_at === expiry &&
        /^[0-9a-f]{64}$/.test(payload.p_request_sha256) &&
        init?.redirect === "error";
      if (!reservationBindingValid) {
        throw new Error("wrong reservation binding");
      }
      if (reservationFailure === "transport") {
        return Promise.reject(new Error("synthetic reservation timeout"));
      }
      if (reservationFailure === "malformed") {
        return Promise.resolve(new Response("invalid json"));
      }
      if (reservationFailure === "policy") throwPolicyRead = true;
      return Promise.resolve(Response.json(reserve));
    }
    if (url.startsWith("https://generativelanguage.googleapis.com/")) {
      providerCalls += 1;
      if (revokeDuringProvider) accessActive = false;
      if (providerTimeout) {
        return Promise.reject(
          new DOMException("synthetic timeout", "TimeoutError"),
        );
      }
      if (providerStatus !== 200) {
        return Promise.resolve(new Response(null, { status: providerStatus }));
      }
      return Promise.resolve(Response.json({
        candidates: [{
          content: {
            parts: [{
              text:
                '{"lines":[{"productName":"Synthetic","quantity":1,"uom":"kg"}]}',
            }],
          },
        }],
      }));
    }
    throw new Error("unexpected synthetic transport");
  };
  const request = () =>
    new Request(qa + "/functions/v1/ai-order-parse", {
      method: "POST",
      headers: { Authorization: "Bearer synthetic.session.fixture" },
      body: JSON.stringify({ mode: "text", text: "1 kg Synthetic" }),
    });
  // A misspelled target must not reach even Auth, much less Gemini.
  target = "https://skhpmltfjgqitkmclb.supabase.co";
  const unknown = await handleGenieOrderRequest(request(), getEnv, fakeFetch);
  if (
    unknown.status !== 401 || authCalls !== 0 || companyCalls !== 0 ||
    providerCalls !== 0 || reservations !== 0
  ) throw new Error("unknown target reached transport");
  target = qa;
  const denied = await handleGenieOrderRequest(request(), getEnv, fakeFetch);
  const denial = await denied.json();
  if (
    denied.status !== 401 || denial.ok !== false ||
    denial.error !== "unauthorized" || Number(authCalls) !== 1 ||
    companyCalls !== 0 || providerCalls !== 0
  ) throw new Error("unlisted caller reached downstream authority");

  // Listing the same authenticated buyer must not bypass company eligibility.
  approved = [a, eligible];
  eligibleCompany = null;
  const ineligible = await handleGenieOrderRequest(
    request(),
    getEnv,
    fakeFetch,
  );
  const ineligibleResult = await ineligible.json();
  if (
    ineligible.status !== 401 || ineligibleResult.ok !== false ||
    ineligibleResult.error !== "unauthorized" || Number(authCalls) !== 2 ||
    Number(companyCalls) !== 1 || Number(providerCalls) !== 0
  ) throw new Error("listed ineligible caller reached provider");

  // Positive control changes only the company eligibility of the listed buyer.
  eligibleCompany = company;
  const allowed = await handleGenieOrderRequest(request(), getEnv, fakeFetch);
  const result = await allowed.json();
  if (
    allowed.status !== 200 || result.ok !== true ||
    Number(authCalls) !== 3 || Number(companyCalls) !== 2 ||
    Number(providerCalls) !== 1 || Number(reservations) !== 1
  ) {
    throw new Error(
      "eligible positive control failed: " + JSON.stringify({
        status: allowed.status,
        authCalls,
        companyCalls,
        providerCalls,
        reservations,
        reservationBindingValid,
      }),
    );
  }

  reserve = false;
  const exhausted = await handleGenieOrderRequest(request(), getEnv, fakeFetch);
  if (exhausted.status !== 429 || Number(providerCalls) !== 1) {
    throw new Error("unreserved request reached provider");
  }
  const malformed = new Request(qa + "/functions/v1/ai-order-parse", {
    method: "POST",
    headers: { Authorization: "Bearer synthetic.session.fixture" },
    body: JSON.stringify({ mode: "text" }),
  });
  const before = reservations;
  const bad = await handleGenieOrderRequest(malformed, getEnv, fakeFetch);
  if (bad.status !== 400 || reservations !== before) {
    throw new Error("invalid payload consumed a reservation");
  }
  const oversized = new Request(qa + "/functions/v1/ai-order-parse", {
    method: "POST",
    headers: { Authorization: "Bearer synthetic.session.fixture" },
    body: "a".repeat(1_500_001),
  });
  const large = await handleGenieOrderRequest(oversized, getEnv, fakeFetch);
  if (large.status !== 400 || reservations !== before) {
    throw new Error("oversized body consumed a reservation");
  }
  reserve = true;
  for (const failure of ["transport", "malformed", "policy"]) {
    reservationFailure = failure;
    const beforeFailure: number = reservations;
    const response = await handleGenieOrderRequest(
      request(),
      getEnv,
      fakeFetch,
    );
    if (
      response.status !== 429 || Number(providerCalls) !== 1 ||
      reservations !== beforeFailure + 1
    ) throw new Error("reservation exception did not fail closed");
    throwPolicyRead = false;
  }
  reservationFailure = "";
  providerStatus = 503;
  revokeDuringProvider = true;
  const interrupted = await handleGenieOrderRequest(
    request(),
    getEnv,
    fakeFetch,
  );
  if (interrupted.status !== 502 || Number(providerCalls) !== 2) {
    throw new Error("revoked window allowed a provider retry");
  }
  // Exercise the actual deployed-handler source and adapter with injected
  // upstream faults, not paid or deliberately induced hosted quota exhaustion.
  accessActive = true;
  revokeDuringProvider = false;
  providerStatus = 429;
  const quotaBefore = Number(providerCalls);
  const quota = await handleGenieOrderRequest(request(), getEnv, fakeFetch);
  const quotaBody = await quota.json();
  if (
    quota.status !== 502 || quotaBody.ok !== false ||
    quotaBody.error !== "AI provider response was invalid" ||
    "lines" in quotaBody || Number(providerCalls) !== quotaBefore + 3
  ) {
    throw new Error(
      "quota exhaustion did not fail closed within three attempts",
    );
  }
  providerTimeout = true;
  const timeoutBefore = Number(providerCalls);
  const timeout = await handleGenieOrderRequest(request(), getEnv, fakeFetch);
  const timeoutBody = await timeout.json();
  if (
    timeout.status !== 502 || timeoutBody.ok !== false ||
    timeoutBody.error !== "AI provider response was invalid" ||
    "lines" in timeoutBody || Number(providerCalls) !== timeoutBefore + 1
  ) throw new Error("provider timeout did not fail closed without retry");

  const wav = () =>
    new Request(qa + "/functions/v1/ai-order-parse", {
      method: "POST",
      headers: { Authorization: "Bearer synthetic.session.fixture" },
      body: JSON.stringify({
        mode: "audio",
        mime_type: "audio/wav",
        content_base64: btoa("RIFF\x04\x00\x00\x00WAVE"),
      }),
    });
  const originalTimeout = AbortSignal.timeout;
  const originalLog = console.error;
  const deadlines: number[] = [];
  const logs: string[] = [];
  AbortSignal.timeout = (milliseconds) => {
    deadlines.push(milliseconds);
    return originalTimeout(milliseconds);
  };
  console.error = (...parts) => logs.push(parts.join(" "));
  try {
    const beforeWav = Number(providerCalls);
    reservationLatencyMs = 20_000;
    const wavTimeout = await handleGenieOrderRequest(
      wav(),
      getEnv,
      fakeFetch,
      now,
    );
    if (
      wavTimeout.status !== 502 || Number(providerCalls) !== beforeWav + 1 ||
      !deadlines.includes(115_000) || deadlines.some((value) =>
        value > 115_000
      ) ||
      !logs.includes(
        "ai-order-parse QA WAV provider failure: INTERPRETER_PROVIDER_TIMEOUT",
      ) || logs.some((value) => value.includes("synthetic timeout"))
    ) throw new Error("QA WAV deadline, attempt cap, or redaction changed");

    deadlines.length = 0;
    logs.length = 0;
    reservationLatencyMs = 135_000;
    const expired = await handleGenieOrderRequest(
      wav(),
      getEnv,
      fakeFetch,
      now,
    );
    if (
      expired.status !== 502 || Number(providerCalls) !== beforeWav + 1 ||
      !logs.includes(
        "ai-order-parse QA WAV provider failure: INTERPRETER_PROVIDER_TIMEOUT",
      )
    ) throw new Error("exhausted QA WAV deadline allowed provider egress");

    await handleGenieOrderRequest(request(), getEnv, fakeFetch, now);
    if (
      !deadlines.some((value) => value > 89_000 && value <= 90_000) ||
      deadlines.some((value) => value > 90_000)
    ) throw new Error("non-WAV deadline changed");
  } finally {
    AbortSignal.timeout = originalTimeout;
    console.error = originalLog;
  }
});
