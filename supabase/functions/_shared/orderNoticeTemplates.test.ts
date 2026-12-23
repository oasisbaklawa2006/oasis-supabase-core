import {
  buildOrderTemplate,
  parseOrderTemplates,
  sendOrderTemplate,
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

/** In-memory tables with the outbox's unique (source, key) index. */
function fakeAdmin(status = "dispatched") {
  const tables: Record<string, Row[]> = {
    orders: [{
      id: "order-1",
      company_id: "company-1",
      order_number: "OB-1042",
      status,
    }],
    companies: [{ id: "company-1", business_name: "Test Sweets" }],
    notification_outbox: [],
  };
  const from = (table: string) => {
    const filters: [string, unknown][] = [];
    let insert: Row | null = null;
    let update: Row | null = null;
    const run = () => {
      const rows = tables[table];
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
  return { from, tables };
}

function harness(
  options: { status?: string; config?: string; result?: TemplateSendResult } =
    {},
) {
  const admin = fakeAdmin(options.status);
  const sends: unknown[] = [];
  const state = {
    result: options.result ??
      {
        ok: true,
        provider: "click2api",
        messageId: "m1",
      } as TemplateSendResult,
  };
  const call = (event = "order_dispatched", companyId = "company-1") =>
    sendOrderTemplate({
      admin,
      languages: parseOrderTemplates(options.config ?? ALL),
      event,
      orderId: "order-1",
      companyId,
      phone: "919800000000",
      send: (content) => {
        sends.push(content);
        return Promise.resolve(state.result);
      },
    });
  return { admin, sends, state, call };
}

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

Deno.test("each event fills its template's blanks in order", () => {
  const build = (event: string, status: string) =>
    buildOrderTemplate(
      event,
      parseOrderTemplates(ALL),
      { order_number: "OB-1042", status },
      "Test Sweets",
    );
  assertEquals(build("order_confirmed", "manufacturing"), {
    name: "order_confirmed",
    language: "en_US",
    parameters: ["Test Sweets", "OB-1042"],
  }, "confirmed");
  assertEquals(
    build("order_dispatched", "dispatched")?.name,
    "order_shipped",
    "dispatched",
  );
  assertEquals(
    build("order_delivered", "delivered")?.parameters,
    ["Test Sweets", "order OB-1042"],
    "delivered",
  );
  assertEquals(build("order_placed", "submitted"), null, "no template");
  assertEquals(build("constructor", "submitted"), null, "inherited key");
});

Deno.test("a template is not sent when the order does not match it", () => {
  const build = (event: string, order: Row) =>
    buildOrderTemplate(event, parseOrderTemplates(ALL), order, "Test Sweets");
  assertEquals(
    build("order_delivered", { order_number: "OB-1", status: "dispatched" }),
    null,
    "not delivered yet",
  );
  assertEquals(
    build("order_confirmed", { order_number: "OB-1", status: "submitted" }),
    null,
    "not confirmed yet",
  );
  assertEquals(
    build("order_dispatched", {
      order_number: "9".repeat(80),
      status: "dispatched",
    }),
    null,
    "order number too long",
  );
});

Deno.test("the provider receives the approved template and server facts", async () => {
  const { admin, sends, call } = harness();
  assertEquals((await call())?.ok, true, "sent");
  assertEquals(sends, [{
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
  }], "payload");
  const row = admin.tables.notification_outbox[0];
  assertEquals(
    [row.status, row.provider_message_id, row.locked_by],
    ["sent", "m1", null],
    "recorded",
  );
});

Deno.test("nothing is sent or recorded when no template applies", async () => {
  const cases = [
    harness({ config: "" }),
    harness({ config: "order_confirmed:en" }),
    harness({ status: "packed_ready" }),
  ];
  for (const { admin, sends, call } of cases) {
    assertEquals(await call(), null, "refusal kept");
    assertEquals(
      [sends.length, admin.tables.notification_outbox.length],
      [0, 0],
      "untouched",
    );
  }
  const other = harness();
  assertEquals(
    await other.call("order_dispatched", "company-2"),
    null,
    "another company's order",
  );
  assertEquals(other.sends.length, 0, "not sent to another company");
});

Deno.test("each order notice is sent once, even when calls overlap", async () => {
  const { sends, call } = harness();
  await Promise.all([call(), call()]);
  assertEquals((await call())?.ok, true, "already sent");
  assertEquals(sends.length, 1, "one send");
});

Deno.test("an unknown outcome is never sent again", async () => {
  const { admin, sends, call } = harness({
    result: { ok: false, provider: "click2api", acceptanceUnknown: true },
  });
  await call();
  assertEquals((await call())?.ok, false, "second call");
  assertEquals(sends.length, 1, "one send");
  assertEquals(
    admin.tables.notification_outbox[0].status,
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
  assertEquals((await retry.call())?.ok, true, "second attempt");
  assertEquals(retry.sends.length, 2, "two attempts");
});

Deno.test("an outbox failure stops the send", async () => {
  const { admin, sends } = harness();
  const broken = {
    from: (table: string) => {
      if (table === "notification_outbox") throw new Error("offline");
      return admin.from(table);
    },
  };
  const result = await sendOrderTemplate({
    admin: broken,
    languages: parseOrderTemplates(ALL),
    event: "order_dispatched",
    orderId: "order-1",
    companyId: "company-1",
    phone: "919800000000",
    send: (content) => {
      sends.push(content);
      return Promise.resolve({ ok: true, provider: "click2api" });
    },
  });
  assertEquals(result?.error, "WA_TEMPLATE_CLAIM_FAILED", "reported");
  assertEquals(sends.length, 0, "not sent");
});

Deno.test("notify-event uses a template only for the buyer's closed window", async () => {
  const source = await Deno.readTextFile(
    new URL("../notify-event/index.ts", import.meta.url),
  );
  for (
    const rule of [
      'block === "WA_SERVICE_WINDOW_CLOSED"\n      ? await closedWindowTemplate?.()',
      'recipient.label === "buyer"\n            ? () =>\n              sendOrderTemplate({',
    ]
  ) {
    assertEquals(source.includes(rule), true, rule);
  }
});
