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
  const getEnv = (name: string): string | undefined => {
    if (name === "SUPABASE_URL") return qa;
    if (name === "SUPABASE_ANON_KEY") return "synthetic-publishable-fixture";
    if (name === "GENIE_QA_PARSER_ACCESS") {
      return JSON.stringify({ users: approved, expires_at: expiry });
    }
    if (name === "GEMINI_API_KEY") return "synthetic-provider-fixture";
  };
  const fakeFetch: typeof fetch = (input) => {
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
    if (url.startsWith("https://generativelanguage.googleapis.com/")) {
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
    Number(providerCalls) !== 1
  ) throw new Error("eligible positive control did not reach provider");
});
