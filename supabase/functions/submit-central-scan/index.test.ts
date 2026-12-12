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
type Fault = "valid" | "missing" | "tampered" | "key" | "reference" | "timestamp" | "timeout" | "unsigned-ingest"
  | "ingest-timeout" | "duplicate-409" | "wrong-ingest-binding" | "missing-ingest-binding"
  | "ingest-body-error" | "body-error-wrong-binding" | "ingest-invalid-json" | "ingest-invalid-utf8" | "ingest-oversized" | "claim-key-mismatch"
  | "readback-valid" | "readback-retired" | "readback-changed" | "readback-pending" | "readback-only"
  | "gate-role-denied" | "order-mismatch" | "order-ineligible" | "history-denied" | "ineligible-pending" | "missing-ingest-authority" | "ineligible-wrong-digest" | "old-database-protocol";

const successes: Fault[] = ["valid", "ingest-timeout", "duplicate-409", "readback-valid", "readback-only", "ingest-body-error", "ineligible-pending"];
const explicit: Fault[] = ["readback-valid", "readback-retired", "readback-changed", "readback-pending"];
const unknownIngest: Fault[] = ["ingest-timeout", "duplicate-409", "wrong-ingest-binding", "missing-ingest-binding", "ingest-body-error", "body-error-wrong-binding"];
async function runScenario(fault: Fault) {
  const saved = new Map(Object.keys(env).map(name => [name, Deno.env.get(name)]));
  const originalFetch = globalThis.fetch;
  let confirms = 0;
  let calls = 0;
  let claims = 0;
  let reads = 0;
  const explicitRead = explicit.includes(fault);
  let ingestBody = JSON.stringify({ idempotency_key: key, payload: { order_id: order } });
  try {
    for (const [name, value] of Object.entries(env)) Deno.env.set(name, value);
    if (fault === "readback-only") Deno.env.delete("CENTRAL_SCAN_INGEST_URL");
    const admin = {
      auth: { getUser: () => Promise.resolve({ data: { user: { id: operator } }, error: null }) },
      rpc: (name: string, args: Record<string, unknown>) => {
        if (name === "trace_scan_claim_v2") {
          claims++;
          assertEquals(args.p_idempotency_key, key);
          assertEquals((args.p_payload as { order_id: string }).order_id, order);
          assertEquals(args.p_operator_id, operator);
          assertEquals(args.p_session_id, session);
          const denied: Partial<Record<Fault,string>> = {
            "gate-role-denied": "42501", "order-mismatch": "22023",
            "order-ineligible": "55000", "history-denied": "42501", "old-database-protocol": "PGRST202",
          };
          if (denied[fault]) return Promise.resolve({ data: null, error: { code: denied[fault] } });
          return Promise.resolve({ data: { status: "ready_to_submit", readback_state: "unverified", idempotency_key: fault === "claim-key-mismatch" ? "wrong-key" : key,
            ingest_allowed: fault === "missing-ingest-authority" ? undefined : !["ineligible-pending","ineligible-wrong-digest"].includes(fault),
            duplicate: ["readback-only","ineligible-pending","ineligible-wrong-digest","missing-ingest-authority"].includes(fault) || unknownIngest.includes(fault) }, error: null });
        }
        if (name === "trace_scan_readback_v1") {
          reads++;
          assertEquals(args.p_operator_id, operator);
          assertEquals(args.p_session_id, session);
          assertEquals(args.p_idempotency_key, key);
          if (reads === 2 && fault === "readback-retired") return Promise.resolve({ data: null, error: { code: "42501" } });
          if (fault === "readback-pending") return Promise.resolve({ data: { status: "retry_pending", readback_state: "unverified" }, error: null });
          const data = { ...receipt, readback_state: "confirmed" };
          if (reads === 2 && fault === "readback-changed") data.central_reference = "CS-changed";
          return Promise.resolve({ data, error: null });
        }
        if (name === "trace_scan_confirm_v1") {
          confirms++;
          assertEquals(calls, ["readback-only","ineligible-pending","ineligible-wrong-digest"].includes(fault) ? 1 : 2);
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
      const ingest = calls === 1 && !explicitRead && !["readback-only","ineligible-pending","ineligible-wrong-digest"].includes(fault);
      assertEquals(String(input), ingest ? env.CENTRAL_SCAN_INGEST_URL : env.CENTRAL_SCAN_READBACK_URL);
      assertEquals(init?.redirect, "error");
      assertEquals(init?.method, "POST");
      const requestBody = String(init?.body);
      const parsed = JSON.parse(requestBody);
      assertEquals(parsed.idempotency_key, key);
      if (ingest) {
        assertEquals(parsed.payload.order_id, order);
        ingestBody = requestBody;
      } else assertEquals(parsed.action, "readback");
      const expectedSignature = await sign(ingest ? requestBody : "POST\n/readback\n" + requestBody);
      assertEquals(new Headers(init?.headers).get("x-oasis-signature"), expectedSignature);
      if (ingest && fault === "ingest-timeout") throw new DOMException("fixture timeout", "TimeoutError");
      if (ingest && (fault === "ingest-body-error" || fault === "body-error-wrong-binding")) {
        const stream = new ReadableStream<Uint8Array>({
          start(controller) { controller.enqueue(new TextEncoder().encode("{")); },
          pull(controller) { controller.error(new Error("fixture response interrupted after headers")); },
        });
        return new Response(stream, { status: 200 });
      }
      if (ingest && unknownIngest.includes(fault)) return new Response("duplicate", { status: 409 });
      if (ingest && fault === "ingest-invalid-json") {
        const malformed = "not-json";
        return new Response(malformed, { headers: { "x-central-signature": await sign(malformed) } });
      }
      if (ingest && fault === "ingest-invalid-utf8") {
        return new Response(new Uint8Array([0xff]), { headers: { "x-central-signature": await sign("\uFFFD") } });
      }
      if (ingest && fault === "ingest-oversized") return new Response("x".repeat(65537));
      if (!ingest && fault === "timeout") throw new DOMException("fixture timeout", "TimeoutError");
      const response: typeof receipt & { ingest_sha256?: string } = { ...receipt };
      if (!ingest) {
        if (unknownIngest.includes(fault) || ["readback-only","ineligible-pending","ineligible-wrong-digest"].includes(fault)) {
          const bytes = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(ingestBody));
          if (fault !== "missing-ingest-binding") response.ingest_sha256 = ["wrong-ingest-binding","body-error-wrong-binding","ineligible-wrong-digest"].includes(fault) ? "0".repeat(64)
            : Array.from(new Uint8Array(bytes), byte => byte.toString(16).padStart(2, "0")).join("");
        }
        if (fault === "key") response.idempotency_key = "another-key";
        if (fault === "reference") response.central_reference = "CS-other";
        if (fault === "timestamp") response.submitted_at = "2026-12-11T19:00:00.123457Z";
      }
      const raw = JSON.stringify(response);
      const unsigned = ingest ? fault === "unsigned-ingest" : fault === "missing";
      const headers = new Headers();
      if (!unsigned) headers.set("x-central-signature", await sign(raw));
      return new Response(!ingest && fault === "tampered" ? raw + " " : raw,
        { status: 200, headers });
    };
    const jwt = "fixture." + btoa(JSON.stringify({ sub: operator, session_id: session })) + ".fixture";
    const request = new Request("https://edge.example.invalid/submit-central-scan", {
      method: "POST", headers: { authorization: "Bearer " + jwt },
      body: JSON.stringify(explicitRead ? { action: "readback", idempotency_key: key } : { idempotency_key: key, payload: { order_id: order.toUpperCase() } }),
    });
    const response = await handleScanRequest(request, factory as never);
    const success = successes.includes(fault);
    assertEquals(claims, explicitRead ? 0 : 1);
    const denied = ["gate-role-denied","history-denied"].includes(fault);
    const claimDenied = denied || ["order-mismatch","order-ineligible","old-database-protocol"].includes(fault);
    assertEquals(response.status, success ? 200 : denied || fault === "readback-retired" ? 403 : fault === "order-mismatch" ? 400 : fault === "readback-pending" ? 202 : 503);
    const body = await response.json();
    if (!claimDenied && fault !== "missing-ingest-authority" && fault !== "readback-retired" && fault !== "claim-key-mismatch") assertEquals(body.ok, success);
    assertEquals(confirms, success && !explicitRead ? 1 : 0);
    const noProvider = claimDenied || fault === "missing-ingest-authority" || fault === "readback-pending" || fault === "claim-key-mismatch";
    const singleProvider = explicitRead || ["ineligible-pending", "ineligible-wrong-digest", "readback-only", "unsigned-ingest", "ingest-invalid-json", "ingest-invalid-utf8", "ingest-oversized"].includes(fault);
    assertEquals(calls, noProvider ? 0 : singleProvider ? 1 : 2);
    if (explicitRead) assertEquals(reads, fault === "readback-pending" ? 1 : 2);
    if (success) assertEquals(body.readback_state, "confirmed");
    else if (!claimDenied && fault !== "missing-ingest-authority" && fault !== "readback-retired" && fault !== "claim-key-mismatch") assertEquals(body.status, "retry_pending");
  } finally {
    globalThis.fetch = originalFetch;
    for (const [name, value] of saved) {
      if (value === undefined) Deno.env.delete(name);
      else Deno.env.set(name, value);
    }
  }
}
for (const fault of ["valid", "missing", "tampered", "key", "reference", "timestamp", "timeout", "unsigned-ingest",
  "ingest-timeout", "duplicate-409", "wrong-ingest-binding", "missing-ingest-binding",
  "readback-valid", "readback-retired", "readback-changed", "readback-pending", "readback-only",
  "ingest-body-error", "body-error-wrong-binding", "ingest-invalid-json", "ingest-invalid-utf8", "ingest-oversized", "claim-key-mismatch", "gate-role-denied", "order-mismatch", "order-ineligible", "history-denied", "ineligible-pending", "missing-ingest-authority", "ineligible-wrong-digest", "old-database-protocol"] as const) {
  Deno.test("WA-18 signed HTTP-to-confirm boundary: " + fault, () => runScenario(fault));
}
