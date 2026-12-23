// Regression tests for the PR 749 repairs. fetch is stubbed: nothing here touches a network.
import { handleRequest as msg91Webhook } from "../msg91-webhook/index.ts";
import { handleRequest as identify } from "../whatsapp-identify-sender/index.ts";
import { extractFromMeta, handleRequest as studioInbox } from "../whatsapp-studio-inbox-webhook/index.ts";
import { resolveProductUtterance } from "../whatsapp-studio-inbox-webhook/_shared/runtime/resolveProductUtterance.ts";
import { expandTokenSynonymsList } from "../whatsapp-studio-inbox-webhook/_shared/runtime/synonymMap.ts";
import { processBarcodeScanIngest } from "./barcode-scan-ingest/ingest.ts";
import { fetchExactEmailRows, ilikeLiteral, sameEmail } from "./literalEmail.ts";
import { projectFunctionUrl } from "./projectEnv.ts";
import { groupMessagesByStitchingWindow } from "./whatsappStitchingWindow.ts";

function assert(condition: unknown, message: string): asserts condition {
  if (!condition) throw new Error(message);
}

const ENV: Record<string, string> = {
  SUPABASE_URL: "http://localhost:54321",
  SUPABASE_SERVICE_ROLE_KEY: "test-service-role-key",
  SUPABASE_ANON_KEY: "test-anon-key",
  MSG91_WEBHOOK_SECRET: "test-webhook-secret",
};

async function withStubs(env: Record<string, string>, run: (bodies: string[]) => Promise<void>) {
  const realGet = Deno.env.get;
  const realFetch = globalThis.fetch;
  const bodies: string[] = [];
  Deno.env.get = (name: string) => new Map(Object.entries(env)).get(name);
  globalThis.fetch = async (input: RequestInfo | URL, init?: RequestInit) => {
    bodies.push(await new Request(input, init).text());
    return new Response("[]", { status: 201, headers: { "Content-Type": "application/json" } });
  };
  try {
    await run(bodies);
  } finally {
    Deno.env.get = realGet;
    globalThis.fetch = realFetch;
  }
}

const post = (body: string, headers: Record<string, string> = {}) =>
  new Request("http://localhost/fn", { method: "POST", body, headers });

Deno.test("project function URL refuses foreign and plaintext hosts", () => {
  assert(
    projectFunctionUrl("https://abc.supabase.co/", "w") === "https://abc.supabase.co/functions/v1/w",
    "hosted",
  );
  assert(projectFunctionUrl("http://kong:8000", "w") === "http://kong:8000/functions/v1/w", "local");
  for (const bad of ["https://evil.example", "http://abc.supabase.co", "https://abc.supabase.co.evil.example"]) {
    let threw = false;
    try {
      projectFunctionUrl(bad, "w");
    } catch {
      threw = true;
    }
    assert(threw, `accepted ${bad}`);
  }
});

Deno.test("synonym lookup survives Object.prototype words", () => {
  const words = ["constructor", "__proto__", "toString"];
  assert(expandTokenSynonymsList(words).join() === words.join(), "unknown words must pass through");
});

Deno.test("barcode ingest keeps its rejection reasons and ignores non-string fields", async () => {
  const good = {
    source_app: "barcode_app",
    order_id: "o1",
    order_number: "SO-2026-0001",
    scan_type: "carton",
    verification_type: "identity_match",
    entity_type: "order",
    barcode_value: "CTN-SO-2026-0001",
    expected_barcode: "CTN-SO-2026-0001",
    verification_status: "verified",
    scan_source: "gun",
  };
  const run = (payload: unknown) =>
    processBarcodeScanIngest({
      headers: { sourceApp: "barcode_app", idempotencyKey: "k", signature: "s" },
      payload,
      idempotencyKey: "k",
      submittedAt: "T",
      db: {
        findScanByIdempotencyKey: () => Promise.resolve(null),
        findOrderById: () => Promise.resolve(null),
        insertScan: () => Promise.reject(new Error("must not insert")),
      },
    });
  for (
    const [payload, reason] of [
      [null, "invalid_payload"],
      [{ ...good, order_id: 7 }, "invalid_payload"],
      [{ ...good, source_app: "other" }, "invalid_source_app"],
      [{ ...good, verification_status: "pending" }, "unverified_payload"],
      [good, "order_not_found"],
    ] as const
  ) {
    const result = await run(payload);
    assert(!result.ok && result.reason === reason, `expected ${reason}`);
  }
});

Deno.test("stitching skips null contacts and groups by window", () => {
  const message = (id: string, contact_id: string, second: number) => ({
    id,
    contact_id,
    content: id,
    created_at: new Date(second * 1000).toISOString(),
  });
  const result = groupMessagesByStitchingWindow(
    [message("1", "a", 0), message("2", null as unknown as string, 1), message("3", "a", 30), message("4", "a", 999)],
    60,
  );
  assert(result.length === 1 && result[0].groups.length === 2, "one contact, two windows");
});

Deno.test("msg91 webhook logs valid delivery events", async () => {
  await withStubs(ENV, async (bodies) => {
    const response = await msg91Webhook(
      post(JSON.stringify({ data: [{ status: "1", mobile: "910000000000", requestId: "r1" }] }), {
        "x-msg91-webhook-secret": "test-webhook-secret",
      }),
    );
    assert(response.status === 200 && (await response.json()).logged === 1, "logged");
    const [row] = JSON.parse(bodies[0]);
    assert(row.phone === "910000000000" && row.request_id === "r1" && row.status === "1", "columns");
  });
});

Deno.test("msg91 webhook keeps a malformed body instead of dropping it", async () => {
  await withStubs(ENV, async (bodies) => {
    const response = await msg91Webhook(
      post("status=1&mobile=9", { "x-msg91-webhook-secret": "test-webhook-secret" }),
    );
    assert(response.status === 200, "accepted");
    assert(JSON.parse(bodies[0])[0].raw_payload.raw === "status=1&mobile=9", "raw body preserved");
  });
});

Deno.test("identify-sender rejects a non-string phone number", async () => {
  await withStubs(ENV, async () => {
    for (const body of ['{"phone_number":123}', "null", "not json"]) {
      const response = await identify(
        post(body, { Authorization: "Bearer test-service-role-key" }),
      );
      assert(response.status === 400, `${body} -> ${response.status}`);
      await response.body?.cancel();
    }
  });
});

Deno.test("studio inbox webhook tolerates malformed provider payloads", async () => {
  const [parsed] = extractFromMeta({
    entry: [{ changes: [{ value: { messages: [{ from: "91", timestamp: "abc" }] } }] }],
  });
  assert(parsed.sender_phone === "91" && !Number.isNaN(Date.parse(parsed.received_at)), "bad timestamp");
  assert(extractFromMeta({ entry: "junk" }).length === 0, "junk entry");

  await withStubs({ ...ENV, WHATSAPP_APP_SECRET: "s" }, async (bodies) => {
    const bad = await studioInbox(post("{"));
    assert(bad.status === 400, "invalid JSON");
    const unsigned = await studioInbox(post('{"entry":[]}'));
    assert(unsigned.status === 401, "unsigned Meta payload");
    const testProvider = await studioInbox(post('{"sender_phone":"9"}'));
    assert(testProvider.status === 403, "test provider disabled by default");
    assert(bodies.length === 0, "nothing reached the database");
  });
});

Deno.test("email lookup cannot select another address through wildcards", () => {
  assert(ilikeLiteral("john_doe%@x.com") === "john\\_doe\\%@x.com", "wildcards escaped");
  assert(sameEmail(" John.Doe@X.com ", "john.doe@x.com"), "case and padding ignored");
  for (const other of ["john_doe@x.com", "john*doe@x.com", "john%@x.com"]) {
    assert(!sameEmail("john.doe@x.com", other), `${other} must not match`);
  }
  assert(!sameEmail(null, "a@x.com"), "missing address");
});

Deno.test("studio inbox reads every message and button replies, not status callbacks", () => {
  const messages = extractFromMeta({
    entry: [
      {
        changes: [{
          value: {
            messages: [
              { from: "1", type: "button", button: { text: "Yes" } },
              { from: "2", type: "interactive", interactive: { list_reply: { title: "Box" } } },
            ],
          },
        }],
      },
      { changes: [{ value: { statuses: [{ status: "read" }] } }] },
    ],
  });
  assert(messages.map((m) => m.message_body).join() === "Yes,Box", "both replies read");
});

Deno.test("resolver does not auto-suggest inactive products or SKU fragments", () => {
  const product = (id: string, sku: string, name: string, is_active: boolean) => ({
    id,
    sku,
    name,
    product_name: null,
    short_name: null,
    category: null,
    subcategory: null,
    is_active,
  });
  const catalog = {
    products: [product("a", "OAS-XYZ-012", "Walnut Tray", true), product("b", "OAS-OLD-1", "Date Cookie", false)],
    aliases: [],
  };
  assert(resolveProductUtterance("12", catalog).resolved_product_id === null, "fragment");
  assert(resolveProductUtterance("date cookie", catalog).resolved_product_id === null, "inactive");
  assert(resolveProductUtterance("OAS-XYZ-012", catalog).resolved_product_id === "a", "full SKU");
});

Deno.test("an asterisk is never sent to ilike as a many-character wildcard", () => {
  assert(ilikeLiteral("*@x.com") === "_@x.com", "narrowed to one character");
  assert(!sameEmail("a@x.com", "*@x.com"), "post-filter rejects the near match");
});

Deno.test("an alias shared within one product group still wins", () => {
  const twin = (id: string) => ({
    id,
    sku: `S-${id}`,
    name: "Pista Roll",
    product_name: null,
    short_name: null,
    category: null,
    subcategory: null,
    is_active: true,
  });
  const alias = (product_id: string) => ({ product_id, alias_text: "green roll", canonical_name: "Pista Roll" });
  const catalog = { products: [twin("a"), twin("b")], aliases: [alias("a"), alias("b")] };
  const out = resolveProductUtterance("green roll", catalog);
  assert(out.resolved_product_id !== null && !out.clarification_required, "one group, one answer");
});

Deno.test("the exact address is found beyond the first page of near matches", async () => {
  const rows = [...Array(150).fill({ email: "axb@x.com" }), { email: "a*b@x.com" }];
  const page = (from: number, to: number) => Promise.resolve({ data: rows.slice(from, to + 1), error: null });
  const found = await fetchExactEmailRows(page, (row) => row.email, "a*b@x.com");
  assert(found.error === null && found.data.length === 1, "exact row kept");
  const endless = () => Promise.resolve({ data: rows.slice(0, 100), error: null });
  const capped = await fetchExactEmailRows(endless, (row) => row.email, "a*b@x.com");
  assert(capped.error !== null && capped.data.length === 0, "fails closed at the cap");
});
