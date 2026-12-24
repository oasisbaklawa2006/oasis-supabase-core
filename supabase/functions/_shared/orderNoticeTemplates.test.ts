import {
  buildOrderTemplate,
  parseOrderTemplates,
  sendOrderNotice,
  templateParameter,
  type TemplateSendResult,
} from "./orderNoticeTemplates.ts";

const assertEquals = (actual: unknown, expected: unknown, label: string) => {
  if (JSON.stringify(actual) !== JSON.stringify(expected)) {
    throw new Error(
      `${label}: expected ${JSON.stringify(expected)}, got ${
        JSON.stringify(actual)
      }`,
    );
  }
};

type Row = Record<string, unknown>;
const ALL = "order_confirmed:en_US,order_shipped:en_US,order_delivered:en_US";

const TARGET: Row = {
  phone: "919800000000",
  customer: "Test Sweets",
  order_number: "OB-1042",
};

/** An in-memory outbox with its unique (source, key) index. */
function fakeAdmin(target: { data: Row | null; error: unknown }) {
  const rows: Row[] = [];
  const calls: unknown[] = [];
  const from = () => {
    const filters: [string, unknown][] = [];
    let insert: Row | null = null;
    let update: Row | null = null;
    const run = () => {
      if (insert) {
        const row: Row = { id: `row-${rows.length + 1}`, ...insert };
        if (
          rows.some((other) =>
            other.source_application === row.source_application &&
            other.idempotency_key === row.idempotency_key
          )
        ) {
          return { data: null, error: { code: "23505", message: "duplicate" } };
        }
        rows.push(row);
        return { data: { ...row }, error: null };
      }
      const row = rows.find((candidate) =>
        filters.every(([column, value]) => candidate[column] === value)
      );
      if (row && update) Object.assign(row, update);
      return { data: row ? { ...row } : null, error: null };
    };
    const query = {
      select: () => query,
      insert: (row: Row) => (insert = row, query),
      update: (row: Row) => (update = row, query),
      eq: (column: string, value: unknown) => (
        filters.push([column, value]), query
      ),
      maybeSingle: () => Promise.resolve(run()),
    };
    return query;
  };
  const rpc = (name: string, args: Row) => {
    calls.push([name, args]);
    return Promise.resolve(target);
  };
  return { from, rpc, rows, calls };
}

const ORDER_ID = "d1900000-0000-4000-8000-000000000024";

function harness(
  options: {
    target?: Row | null;
    targetError?: unknown;
    config?: string;
    block?: string | null;
    result?: TemplateSendResult;
  } = {},
) {
  const admin = fakeAdmin({
    data: options.target === undefined ? TARGET : options.target,
    error: options.targetError ?? null,
  });
  const sends: unknown[] = [];
  const state = {
    result: options.result ??
      {
        ok: true,
        provider: "click2api",
        messageId: "m1",
      } as TemplateSendResult,
  };
  const call = (
    notice = "order_dispatched",
    client: unknown = admin,
    orderId = ORDER_ID,
  ) =>
    sendOrderNotice({
      admin: client,
      languages: parseOrderTemplates(options.config ?? ALL),
      notice,
      orderId,
      sendBlock: () => Promise.resolve(options.block ?? null),
      send: (phone, content) => {
        sends.push([phone, content]);
        return Promise.resolve(state.result);
      },
    });
  return { admin, sends, state, call };
}

Deno.test("another spelling of an order cannot repeat its notice", async () => {
  const { admin, sends, call } = harness();
  await call();
  for (
    const spelling of [
      ORDER_ID.toUpperCase(),
      `{${ORDER_ID}}`,
      ORDER_ID.replaceAll("-", ""),
      ` ${ORDER_ID}`,
    ]
  ) {
    const result = await call(undefined, undefined, spelling);
    assertEquals(result.error, "WA_ORDER_NOTICE_INVALID", spelling);
  }
  assertEquals([sends.length, admin.rows.length], [1, 1], "sent once");
});

Deno.test("templates are off unless the setting is fully valid", () => {
  assertEquals([...parseOrderTemplates(undefined)], [], "unset");
  assertEquals([...parseOrderTemplates(" ")], [], "blank");
  assertEquals(
    [...parseOrderTemplates("order_confirmed:en, order_shipped:en_US")],
    [["order_confirmed", "en"], ["order_shipped", "en_US"]],
    "valid",
  );
  for (
    const bad of [
      "true",
      "order_confirmed",
      "order_confirmed:EN",
      "payment_reminder_1:en",
      "order_confirmed:en,order_confirmed:en_US",
      "order_confirmed:en:x",
      "order_confirmed:en,",
    ]
  ) {
    assertEquals([...parseOrderTemplates(bad)], [], bad);
  }
});

Deno.test("parameters are single-line and bounded", () => {
  assertEquals(templateParameter(" A\n\tB    C "), "A B C", "whitespace");
  assertEquals(templateParameter(" \n "), null, "blank");
  assertEquals(templateParameter(42), null, "not text");
  const long = templateParameter("x".repeat(200)) ?? "";
  assertEquals([long.length, long.endsWith("…")], [60, true], "shortened");
});

Deno.test("each notice fills its template's blanks in order", () => {
  const build = (notice: string, facts: Row = TARGET) =>
    buildOrderTemplate(notice, parseOrderTemplates(ALL), facts);
  assertEquals(build("order_confirmed"), {
    name: "order_confirmed",
    language: "en_US",
    parameters: ["Test Sweets", "OB-1042"],
  }, "confirmed");
  assertEquals(build("order_dispatched")?.name, "order_shipped", "dispatched");
  assertEquals(
    build("order_delivered")?.parameters,
    ["Test Sweets", "order OB-1042"],
    "delivered",
  );
  assertEquals(build("order_placed"), null, "no template");
  assertEquals(
    build("order_confirmed", { ...TARGET, order_number: "9".repeat(80) }),
    null,
    "order number too long",
  );
  assertEquals(
    build("order_confirmed", { ...TARGET, customer: " " }),
    null,
    "no customer name",
  );
});

Deno.test("Core's recipient and facts reach the provider", async () => {
  const { admin, sends, call } = harness({
    block: "WA_SERVICE_WINDOW_CLOSED",
  });
  assertEquals((await call()).ok, true, "sent in a closed window");
  assertEquals(admin.calls, [[
    "whatsapp_order_notice_target_v1",
    { p_order_id: ORDER_ID, p_notice: "order_dispatched" },
  ]], "Core was asked");
  assertEquals(sends, [["919800000000", {
    type: "template",
    template: {
      name: "order_shipped",
      language: { code: "en_US" },
      components: [{
        type: "body",
        parameters: [
          { type: "text", text: "Test Sweets" },
          { type: "text", text: "OB-1042" },
        ],
      }],
    },
  }]], "payload");
  const [row] = admin.rows;
  assertEquals(
    [row.status, row.provider_message_id, row.locked_by],
    ["sent", "m1", null],
    "recorded",
  );
});

Deno.test("a refusal sends and records nothing", async () => {
  const cases: Array<[string, Parameters<typeof harness>[0], string?]> = [
    ["WA_NOTICE_SWITCHED_OFF", { config: "" }],
    ["WA_NOTICE_SWITCHED_OFF", { config: "order_confirmed:en" }],
    ["WA_ORDER_NOTICE_INVALID", {}, "payment_reminder"],
    ["WA_NOTICE_PERMISSION_MISSING", {
      target: { reason: "WA_NOTICE_PERMISSION_MISSING" },
    }],
    ["WA_NOTICE_TARGET_UNAVAILABLE", { target: null }],
    ["WA_NOTICE_TARGET_UNAVAILABLE", { targetError: { message: "offline" } }],
    ["WA_NOTICE_FACTS_INVALID", { target: { phone: "919800000000" } }],
    ["WA_CONTACT_OPTED_OUT", { block: "WA_CONTACT_OPTED_OUT" }],
    ["WA_SEND_POLICY_UNAVAILABLE", { block: "WA_SEND_POLICY_UNAVAILABLE" }],
  ];
  for (const [reason, options, notice] of cases) {
    const { admin, sends, call } = harness(options);
    assertEquals((await call(notice)).error, reason, reason);
    assertEquals([sends.length, admin.rows.length], [0, 0], "untouched");
  }
});

Deno.test("each order notice is sent once, even when calls overlap", async () => {
  const { sends, call } = harness();
  await Promise.all([call(), call()]);
  assertEquals((await call()).ok, true, "already sent");
  assertEquals(sends.length, 1, "one send");
});

Deno.test("an unknown outcome is never sent again", async () => {
  const { admin, sends, call } = harness({
    result: { ok: false, provider: "click2api", acceptanceUnknown: true },
  });
  await call();
  assertEquals((await call()).ok, false, "second call");
  assertEquals(sends.length, 1, "one send");
  assertEquals(
    admin.rows[0].status,
    "quarantined",
    "left for a person",
  );
});

Deno.test("a definite refusal can be tried again, up to the limit", async () => {
  const { sends, call } = harness({
    result: { ok: false, provider: "click2api", error: "refused" },
  });
  for (let i = 0; i < 7; i += 1) await call();
  assertEquals(sends.length, 5, "limited");

  const retry = harness({
    result: { ok: false, provider: "click2api", error: "refused" },
  });
  await retry.call();
  retry.state.result = { ok: true, provider: "click2api" };
  assertEquals((await retry.call()).ok, true, "second attempt");
  assertEquals(retry.sends.length, 2, "two attempts");
});

Deno.test("an outbox failure stops the send", async () => {
  const { admin, sends, call } = harness();
  const broken = {
    rpc: admin.rpc,
    from: () => {
      throw new Error("offline");
    },
  };
  const result = await call("order_dispatched", broken);
  assertEquals(result.error, "WA_NOTICE_CLAIM_FAILED", "reported");
  assertEquals(sends.length, 0, "not sent");
});

Deno.test("notify-event accepts no recipient or wording for a notice", async () => {
  const source = await Deno.readTextFile(
    new URL("../notify-event/index.ts", import.meta.url),
  );
  const route = source.slice(
    source.indexOf('if (event === "order_status_notice") {'),
    source.indexOf("const subject = asString(payload.subject);"),
  );
  for (
    const rule of [
      '!["event", "orderId", "notice"].includes(key)',
      "sendBlock: (phone) => whatsappSendBlock(admin, phone)",
    ]
  ) {
    assertEquals(route.includes(rule), true, rule);
  }
  assertEquals(/payload\.(phone|companyId|message)/.test(route), false, "none");
});
