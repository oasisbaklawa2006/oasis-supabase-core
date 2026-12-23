// Negative (and one positive) auth tests for the endpoints hardened in C-01.
// fetch is stubbed: nothing here touches a network or a database.
import { handleRequest as identify } from "../whatsapp-identify-sender/index.ts";
import { handleRequest as classify } from "../whatsapp-classify-intent/index.ts";
import { handleRequest as route } from "../whatsapp-route-packet/index.ts";
import { handleRequest as validateUser } from "../validate-user/index.ts";
import { handleRequest as msg91Webhook } from "../msg91-webhook/index.ts";
import { handleRequest as aiProxy } from "../ai-gateway-proxy/index.ts";

const URL_BASE = "http://supabase.test";
const SERVICE_KEY = "test-service-role-key";
const WEBHOOK_SECRET = "test-webhook-secret";

function assert(condition: unknown, message: string): asserts condition {
  if (!condition) throw new Error(message);
}

type Call = { url: string; method: string; body: string };
type Stub = {
  user?: boolean;
  staff?: boolean;
  permission?: boolean;
  rows?: Record<string, unknown>;
};

async function withStubs(
  stub: Stub,
  run: (calls: Call[]) => Promise<void>,
): Promise<void> {
  const env: Record<string, string> = {
    SUPABASE_URL: URL_BASE,
    SUPABASE_SERVICE_ROLE_KEY: SERVICE_KEY,
    SUPABASE_ANON_KEY: "test-anon-key",
    MSG91_WEBHOOK_SECRET: WEBHOOK_SECRET,
    AI_PROXY_SECRET: "test-proxy-secret",
  };
  const previous = Object.keys(env).map((k) => [k, Deno.env.get(k)] as const);
  for (const [k, v] of Object.entries(env)) Deno.env.set(k, v);

  const calls: Call[] = [];
  const realFetch = globalThis.fetch;
  globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
    const request = new Request(input, init);
    const url = new URL(request.url);
    const body = request.method === "GET" ? "" : await request.text();
    calls.push({ url: url.pathname, method: request.method, body });
    const reply = (data: unknown, status = 200) =>
      new Response(JSON.stringify(data), {
        status,
        headers: { "Content-Type": "application/json" },
      });
    if (url.pathname === "/auth/v1/user") {
      return stub.user
        ? reply({ id: "00000000-0000-4000-8000-000000000001" })
        : reply({ message: "invalid token" }, 401);
    }
    if (url.pathname === "/rest/v1/rpc/is_internal_staff") {
      return reply(stub.staff === true);
    }
    if (url.pathname === "/rest/v1/rpc/has_whatsapp_permission") {
      return reply(stub.permission === true);
    }
    const table = url.pathname.replace("/rest/v1/", "");
    return reply(stub.rows?.[table] ?? []);
  }) as typeof fetch;

  try {
    await run(calls);
  } finally {
    globalThis.fetch = realFetch;
    for (const [k, v] of previous) {
      if (v === undefined) Deno.env.delete(k);
      else Deno.env.set(k, v);
    }
  }
}

function post(body: unknown, headers: Record<string, string> = {}): Request {
  return new Request("http://edge.test/fn", {
    method: "POST",
    headers: { "Content-Type": "application/json", ...headers },
    body: JSON.stringify(body),
  });
}

const dataCalls = (calls: Call[]) =>
  calls.filter((c) =>
    c.url.startsWith("/rest/v1/") && !c.url.startsWith("/rest/v1/rpc/")
  );

const WA: Array<[string, (r: Request) => Promise<Response>, unknown]> = [
  ["whatsapp-identify-sender", identify, { phone_number: "9876543210" }],
  ["whatsapp-classify-intent", classify, { packet_id: "p1" }],
  ["whatsapp-route-packet", route, { packet_id: "p1" }],
];
const BEARER = { Authorization: "Bearer user-jwt" };

for (const [name, handler, body] of WA) {
  Deno.test(`${name}: anonymous and invalid tokens get 401 with no data access`, async () => {
    await withStubs({ user: false }, async (calls) => {
      assert((await handler(post(body))).status === 401, "anonymous");
      assert((await handler(post(body, BEARER))).status === 401, "bad token");
      assert(dataCalls(calls).length === 0, "data was read");
    });
  });

  Deno.test(`${name}: non-staff and staff without wa.intake.read get 403`, async () => {
    for (const stub of [{ user: true }, { user: true, staff: true }]) {
      await withStubs(stub, async (calls) => {
        assert((await handler(post(body, BEARER))).status === 403, "not 403");
        assert(dataCalls(calls).length === 0, "data was read");
      });
    }
  });

  Deno.test(`${name}: permitted staff and service role pass; no wildcard CORS`, async () => {
    await withStubs({ user: true, staff: true, permission: true }, async () => {
      for (const token of ["user-jwt", SERVICE_KEY]) {
        const response = await handler(post(body, {
          Authorization: `Bearer ${token}`,
          Origin: "https://evil.example",
        }));
        assert(response.status === 200, `status ${response.status}`);
        assert(
          response.headers.get("Access-Control-Allow-Origin") === null,
          "unlisted origin allowed",
        );
      }
    });
  });
}

Deno.test("whatsapp-classify-intent: database errors are not echoed", async () => {
  await withStubs({}, async () => {
    const stubbed = globalThis.fetch;
    globalThis.fetch = ((input: RequestInfo | URL, init?: RequestInit) => {
      const request = new Request(input, init);
      return request.url.includes("/rest/v1/whatsapp_messages")
        ? Promise.resolve(
          new Response(JSON.stringify({ message: "secret_column_detail" }), {
            status: 400,
            headers: { "Content-Type": "application/json" },
          }),
        )
        : stubbed(input, init);
    }) as typeof fetch;
    const response = await classify(
      post({ packet_id: "p1" }, { Authorization: `Bearer ${SERVICE_KEY}` }),
    );
    assert(response.status === 500, "status");
    assert(!(await response.text()).includes("secret_column"), "leaked");
  });
});

Deno.test("validate-user: retired, identical 410 for every identifier, no data access", async () => {
  await withStubs({}, async (calls) => {
    const bodies = new Set<string>();
    for (const identifier of ["%", "987654", "real@example.com"]) {
      const response = await validateUser(post({ identifier }));
      assert(response.status === 410, "status");
      bodies.add(await response.text());
    }
    assert(bodies.size === 1, "responses differ");
    assert(calls.length === 0, "network was used");
  });
});

const EVIL = "<a href=//evil.example>click</a>";
const failureEvent = { status: "failed", mobile: EVIL, reason: EVIL };

Deno.test("msg91-webhook: unsigned or wrongly signed requests write nothing", async () => {
  await withStubs({}, async (calls) => {
    assert((await msg91Webhook(post(failureEvent))).status === 401, "unsigned");
    const wrong = post(failureEvent, { "x-msg91-webhook-secret": "nope" });
    assert((await msg91Webhook(wrong)).status === 401, "wrong secret");
    assert(calls.length === 0, "database was touched");
  });
});

Deno.test("msg91-webhook: fails closed when the secret is not configured", async () => {
  await withStubs({}, async (calls) => {
    Deno.env.delete("MSG91_WEBHOOK_SECRET");
    const response = await msg91Webhook(
      post(failureEvent, { "x-msg91-webhook-secret": "" }),
    );
    assert(response.status === 503, "status");
    assert(calls.length === 0, "database was touched");
  });
});

Deno.test("msg91-webhook: admin notification carries no provider text", async () => {
  await withStubs({ rows: { users: [{ id: "admin-1" }] } }, async (calls) => {
    const response = await msg91Webhook(
      post(failureEvent, { "x-msg91-webhook-secret": WEBHOOK_SECRET }),
    );
    assert(response.status === 200, "status");
    const notification = calls.find((c) =>
      c.url === "/rest/v1/notifications" && c.method === "POST"
    );
    assert(notification, "no notification written");
    assert(!notification.body.includes("evil"), "provider text injected");
  });
});

Deno.test("ai-gateway-proxy: missing or wrong secret gets 401", async () => {
  await withStubs({}, async (calls) => {
    const attempts: Record<string, string>[] = [
      {},
      { Authorization: "Bearer test-proxy-secreX" },
    ];
    for (const headers of attempts) {
      assert((await aiProxy(post({}, headers))).status === 401, "status");
    }
    assert(calls.length === 0, "gateway was called");
  });
});
