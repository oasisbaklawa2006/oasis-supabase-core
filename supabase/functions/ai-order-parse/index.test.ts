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
  let approved = [a, b];
  let eligibleCompany: string | null = company;
  let authCalls = 0;
  let companyCalls = 0;
  let providerCalls = 0;
  let reservationCalls = 0;
  let reserve = true;
  let budgetRun: string | undefined = a;
  let ledgerUnavailable = false;
  const getEnv = (name: string): string | undefined => {
    if (name === "SUPABASE_URL") return qa;
    if (name === "SUPABASE_ANON_KEY") return "synthetic-publishable-fixture";
    if (name === "GENIE_QA_PARSER_ACCESS") {
      return JSON.stringify({ users: approved, expires_at: expiry });
    }
    if (name === "GEMINI_API_KEY") return "synthetic-provider-fixture";
    if (name === "GENIE_QA_PARSER_BUDGET_RUN") return budgetRun;
    if (name === "SUPABASE_SERVICE_ROLE_KEY") {
      return "synthetic-service-fixture";
    }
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
    if (url === qa + "/rest/v1/rpc/reserve_genie_qa_parser_attempts_v1") {
      reservationCalls += 1;
      const headers = new Headers(init?.headers);
      const body = JSON.parse(String(init?.body));
      if (
        headers.get("Authorization") !== "Bearer synthetic-service-fixture" ||
        headers.get("apikey") !== "synthetic-service-fixture" ||
        init?.redirect !== "error" || body.p_run_id !== a ||
        body.p_user_id !== eligible || body.p_company_id !== company ||
        body.p_expires_at !== expiry ||
        !/^[0-9a-f]{64}$/.test(body.p_payload_sha256)
      ) throw new Error("reservation binding or credential mismatch");
      if (ledgerUnavailable) return Promise.reject(new Error("offline"));
      return Promise.resolve(Response.json(reserve));
    }
    if (url.startsWith("https://generativelanguage.googleapis.com/")) {
      if (init?.redirect !== "error") throw new Error("redirect not denied");
      providerCalls += 1;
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
  const denied = await handleGenieOrderRequest(request(), getEnv, fakeFetch);
  const denial = await denied.json();
  if (
    denied.status !== 401 || denial.ok !== false ||
    denial.error !== "unauthorized" || authCalls !== 1 ||
    companyCalls !== 0 || providerCalls !== 0 || reservationCalls !== 0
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
    Number(companyCalls) !== 1 || Number(providerCalls) !== 0 ||
    Number(reservationCalls) !== 0
  ) throw new Error("listed ineligible caller reached provider");

  // Positive control changes only the company eligibility of the listed buyer.
  eligibleCompany = company;
  const allowed = await handleGenieOrderRequest(request(), getEnv, fakeFetch);
  const result = await allowed.json();
  if (
    allowed.status !== 200 || result.ok !== true ||
    Number(authCalls) !== 3 || Number(companyCalls) !== 2 ||
    Number(providerCalls) !== 1 || Number(reservationCalls) !== 1
  ) throw new Error("eligible positive control did not reach provider");

  reserve = false;
  const duplicate = await handleGenieOrderRequest(request(), getEnv, fakeFetch);
  if (duplicate.status !== 403 || Number(providerCalls) !== 1) {
    throw new Error("duplicate reservation reached provider");
  }
  ledgerUnavailable = true;
  const unavailable = await handleGenieOrderRequest(
    request(),
    getEnv,
    fakeFetch,
  );
  if (unavailable.status !== 403 || Number(providerCalls) !== 1) {
    throw new Error("unavailable ledger reached provider");
  }
  budgetRun = undefined;
  const absent = await handleGenieOrderRequest(request(), getEnv, fakeFetch);
  if (
    absent.status !== 403 || Number(reservationCalls) !== 3 ||
    Number(providerCalls) !== 1
  ) throw new Error("missing budget run reached provider");
  const invalid = await handleGenieOrderRequest(
    new Request(qa + "/functions/v1/ai-order-parse", {
      method: "POST",
      headers: { Authorization: "Bearer synthetic.session.fixture" },
      body: JSON.stringify({ mode: "text" }),
    }),
    getEnv,
    fakeFetch,
  );
  if (
    invalid.status !== 400 || Number(reservationCalls) !== 3 ||
    Number(providerCalls) !== 1
  ) throw new Error("invalid payload consumed a reservation");
});
