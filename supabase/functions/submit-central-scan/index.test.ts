import { assertEquals } from "https://deno.land/std@0.224.0/assert/mod.ts";
import { handleScanRequest } from "./index.ts";

const operator = "11111111-1111-4111-8111-111111111111";
const session = "33333333-3333-4333-8333-333333333333";
const order = "abcdefab-1234-4123-8123-abcdefabcdef";
const key = "barcode_app|dispatch_gate|CTN-SO-2026-0001|" + order;
const secret = "OFFLINE_WA18_FIXTURE_ONLY";
const receipt = { status: "submitted", idempotency_key: key, central_reference: "CS-real-001",
  submitted_at: "2026-12-11T19:00:00.123456Z" };
const env = {
  SUPABASE_URL: "https://db.example.invalid",
  SUPABASE_ANON_KEY: "fixture-anon",
  SUPABASE_SERVICE_ROLE_KEY: "fixture-service",
  CENTRAL_SCAN_INGEST_URL: "https://central.example.invalid/ingest",
  CENTRAL_SCAN_READBACK_URL: "https://central.example.invalid/readback",
  CENTRAL_SCAN_ALLOWED_ORIGIN: "https://central.example.invalid",
  CENTRAL_SCAN_SHARED_SECRET: secret,
};
async function sign(raw: string): Promise<string> {
  const cryptoKey = await crypto.subtle.importKey("raw", new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const bytes = await crypto.subtle.sign("HMAC", cryptoKey, new TextEncoder().encode(raw));
  return Array.from(new Uint8Array(bytes), b => b.toString(16).padStart(2, "0")).join("");
}
type Fault = "valid" | "missing" | "tampered" | "key" | "reference" | "timestamp" | "timeout" | "unsigned-ingest";
async function runScenario(fault: Fault) {
  const saved = new Map(Object.keys(env).map(name => [name, Deno.env.get(name)]));
  const originalFetch = globalThis.fetch;
  let confirms = 0;
  let calls = 0;
  let claims = 0;
  try {
    for (const [name, value] of Object.entries(env)) Deno.env.set(name, value);
    const admin = {
      auth: { getUser: () => Promise.resolve({ data: { user: { id: operator } }, error: null }) },
      rpc: (name: string, args: Record<string, unknown>) => {
        if (name === "trace_scan_claim_v1") {
          claims++;
          assertEquals(args.p_idempotency_key, key);
          assertEquals((args.p_payload as { order_id: string }).order_id, order);
          assertEquals(args.p_operator_id, operator);
          assertEquals(args.p_session_id, session);
          return Promise.resolve({ data: { status: "ready_to_submit", readback_state: "unverified", duplicate: false }, error: null });
        }
        if (name === "trace_scan_confirm_v1") {
          confirms++;
          assertEquals(calls, 2);
          assertEquals(args.p_central_reference, receipt.central_reference);
          assertEquals(args.p_idempotency_key, key);
          return Promise.resolve({ data: { ...receipt, readback_state: "confirmed" }, error: null });
        }
        throw new Error("Unexpected ledger RPC: " + name);
      },
    };
    const scoped = { rpc: (name: string) => Promise.resolve({ data: name === "trace_role_allowed_v1" ? true : [], error: null }) };
    const factory = (_url: string, token: string) => token === env.SUPABASE_SERVICE_ROLE_KEY ? admin : scoped;
    globalThis.fetch = async (input, init) => {
      calls++;
      assertEquals(String(input), calls === 1 ? env.CENTRAL_SCAN_INGEST_URL : env.CENTRAL_SCAN_READBACK_URL);
      assertEquals(init?.redirect, "error");
      assertEquals(init?.method, "POST");
      const requestBody = String(init?.body);
      const parsed = JSON.parse(requestBody);
      assertEquals(parsed.idempotency_key, key);
      if (calls === 1) assertEquals(parsed.payload.order_id, order);
      else assertEquals(parsed.action, "readback");
      const expectedSignature = await sign(calls === 1 ? requestBody : "POST\n/readback\n" + requestBody);
      assertEquals(new Headers(init?.headers).get("x-oasis-signature"), expectedSignature);
      if (calls === 2 && fault === "timeout") throw new DOMException("fixture timeout", "TimeoutError");
      const response = { ...receipt };
      if (calls === 2) {
        if (fault === "key") response.idempotency_key = "another-key";
        if (fault === "reference") response.central_reference = "CS-other";
        if (fault === "timestamp") response.submitted_at = "2026-12-11T19:00:00.123457Z";
      }
      const raw = JSON.stringify(response);
      const unsigned = calls === 1 ? fault === "unsigned-ingest" : fault === "missing";
      const headers = new Headers();
      if (!unsigned) headers.set("x-central-signature", await sign(raw));
      return new Response(calls === 2 && fault === "tampered" ? JSON.stringify({ ...response, central_reference: "CS-tampered" }) : raw,
        { status: 200, headers });
    };
    const jwt = "fixture." + btoa(JSON.stringify({ sub: operator, session_id: session })) + ".fixture";
    const request = new Request("https://edge.example.invalid/submit-central-scan", {
      method: "POST", headers: { authorization: "Bearer " + jwt },
      body: JSON.stringify({ idempotency_key: key, payload: { order_id: order.toUpperCase() } }),
    });
    const response = await handleScanRequest(request, factory as never);
    assertEquals(claims, 1);
    assertEquals(response.status, fault === "valid" ? 200 : 503);
    const body = await response.json();
    assertEquals(body.ok, fault === "valid");
    assertEquals(confirms, fault === "valid" ? 1 : 0);
    assertEquals(calls, fault === "unsigned-ingest" ? 1 : 2);
    if (fault === "valid") assertEquals(body.readback_state, "confirmed");
    else assertEquals(body.status, "retry_pending");
  } finally {
    globalThis.fetch = originalFetch;
    for (const [name, value] of saved) {
      if (value === undefined) Deno.env.delete(name);
      else Deno.env.set(name, value);
    }
  }
}
for (const fault of ["valid", "missing", "tampered", "key", "reference", "timestamp", "timeout", "unsigned-ingest"] as const) {
  Deno.test("WA-18 signed HTTP-to-confirm boundary: " + fault, () => runScenario(fault));
}
