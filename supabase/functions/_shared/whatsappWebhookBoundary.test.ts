import { authenticateAndParseWebhook, click2ApiHeaderToken, detectWebhookStatusEvent } from "./whatsappWebhookBoundary.ts";

const encoder = new TextEncoder();

async function sign(body: Uint8Array, secret: string): Promise<string> {
  const key = await crypto.subtle.importKey(
    "raw",
    encoder.encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const bodyBuffer = body.slice().buffer;
  const signature = new Uint8Array(await crypto.subtle.sign("HMAC", key, bodyBuffer));
  const hex = Array.from(signature).map((byte) => byte.toString(16).padStart(2, "0")).join("");
  return `sha256=${hex}`;
}

Deno.test("Click2API auth rejects invalid token before malformed JSON parsing", async () => {
  const result = await authenticateAndParseWebhook({
    rawBody: encoder.encode("not-json"),
    requestUrl: "https://example.test/functions/v1/whatsapp-webhook?source=click2api&token=wrong",
    signatureHeader: null,
    verifyToken: "expected",
    appSecret: "unused",
  });
  if (result.ok || result.status !== 403 || result.code !== "verify_token_invalid") {
    throw new Error("invalid Click2API token did not win over JSON parsing");
  }
});

Deno.test("direct Meta auth rejects missing signature before malformed JSON parsing", async () => {
  const result = await authenticateAndParseWebhook({
    rawBody: encoder.encode("not-json"),
    requestUrl: "https://example.test/functions/v1/whatsapp-webhook",
    signatureHeader: null,
    verifyToken: "unused",
    appSecret: "meta-secret",
  });
  if (result.ok || result.status !== 401 || result.code !== "signature_missing") {
    throw new Error("missing Meta signature did not win over JSON parsing");
  }
});

Deno.test("direct Meta auth rejects missing signature even when app secret is absent", async () => {
  const result = await authenticateAndParseWebhook({
    rawBody: encoder.encode('{"entry":[]}'),
    requestUrl: "https://example.test/functions/v1/whatsapp-webhook",
    signatureHeader: null,
    verifyToken: "unused",
    appSecret: undefined,
  });
  if (result.ok || result.status !== 401 || result.code !== "signature_missing") {
    throw new Error("missing Meta signature must fail closed before app-secret readiness");
  }
});

Deno.test("authenticated malformed JSON is rejected without payload processing", async () => {
  const result = await authenticateAndParseWebhook({
    rawBody: encoder.encode("not-json"),
    requestUrl: "https://example.test/functions/v1/whatsapp-webhook?source=click2api&token=expected",
    signatureHeader: null,
    verifyToken: "expected",
    appSecret: "unused",
  });
  if (result.ok || result.status !== 400 || result.code !== "invalid_json") {
    throw new Error("authenticated malformed JSON was not rejected");
  }
});

Deno.test("Click2API queue callback is classified as status", async () => {
  const body = encoder.encode(JSON.stringify({
    messaging_channel: "whatsapp",
    message: { queue_id: "q-1", message_status: "sent" },
    response: { messages: [{ id: "wamid-1" }] },
  }));
  const result = await authenticateAndParseWebhook({
    rawBody: body,
    requestUrl: "https://example.test/functions/v1/whatsapp-webhook?source=click2api&token=expected",
    signatureHeader: null,
    verifyToken: "expected",
    appSecret: "unused",
  });
  if (!result.ok || result.statusEvent?.status !== "sent" || result.statusEvent.providerMessageId !== "wamid-1") {
    throw new Error("Click2API status callback was not classified correctly");
  }
});

Deno.test("nested Meta status callback is classified after valid signature", async () => {
  const secret = "meta-secret";
  const body = encoder.encode(JSON.stringify({
    entry: [{ changes: [{ value: { statuses: [{ id: "wamid-2", status: "delivered" }] } }] }],
  }));
  const result = await authenticateAndParseWebhook({
    rawBody: body,
    requestUrl: "https://example.test/functions/v1/whatsapp-webhook",
    signatureHeader: await sign(body, secret),
    verifyToken: "unused",
    appSecret: secret,
  });
  if (!result.ok || result.statusEvent?.status !== "delivered" || result.statusEvent.providerMessageId !== "wamid-2") {
    throw new Error("Meta status callback was not classified correctly");
  }
});

Deno.test("ordinary authenticated payload is not mistaken for status", async () => {
  const body = encoder.encode(JSON.stringify({ message: "hello", from: "919999999999" }));
  const result = await authenticateAndParseWebhook({
    rawBody: body,
    requestUrl: "https://example.test/functions/v1/whatsapp-webhook?source=click2api&token=expected",
    signatureHeader: null,
    verifyToken: "expected",
    appSecret: "unused",
  });
  if (!result.ok || result.statusEvent !== null || result.payload.message !== "hello") {
    throw new Error("ordinary Click2API payload was altered or misclassified");
  }
});

Deno.test("detectWebhookStatusEvent ignores non-status payloads", () => {
  if (detectWebhookStatusEvent({ message: "hello" }) !== null) {
    throw new Error("non-status payload misclassified");
  }
});

Deno.test("Meta multi-entry, multi-change, multi-status callbacks preserve every ID and failure", async () => {
  const { detectWebhookStatusEvents } = await import("./whatsappWebhookBoundary.ts");
  const parsed = detectWebhookStatusEvents({
    entry: [
      { changes: [{ value: { statuses: [
        { id: "wamid.A", status: "delivered" },
        { id: "wamid.B", status: "failed", errors: [{ code: 131026, title: "private" }] },
      ] } }] },
      { changes: [{ value: { statuses: [{ id: "wamid.C", status: "read" }] } }] },
    ],
  });
  if (parsed.length !== 3) throw new Error("callback batch truncated");
  if (parsed.map((x) => x.providerMessageId).join(",") !== "wamid.A,wamid.B,wamid.C") {
    throw new Error("provider IDs not preserved");
  }
  if (parsed[1].providerErrorCode !== "131026") throw new Error("failure code lost");
});
Deno.test("malformed status members are quarantined without aborting valid siblings", async () => {
  const { detectWebhookStatusEventsWithQuarantine } = await import("./whatsappWebhookBoundary.ts");
  const parsed = detectWebhookStatusEventsWithQuarantine({
    entry: [{ changes: [{ value: { statuses: [
      { id: "wamid.A", status: "delivered" },
      { id: "wamid.B" },
      null,
      { id: "wamid.C", status: "x".repeat(100) },
    ] } }] }],
  });
  if (parsed.events.length !== 1 || parsed.events[0].providerMessageId !== "wamid.A") {
    throw new Error("valid status sibling was lost");
  }
  if (parsed.quarantined.length < 3) {
    throw new Error("expected quarantined malformed members");
  }
});

Deno.test("Meta signature is validated before accepting a status batch", async () => {
  const body = encoder.encode(JSON.stringify({entry:[{changes:[{value:{statuses:[
    {id:"wamid.one",status:"delivered"},{id:"wamid.two",status:"read"}
  ]}}]}]}));
  const signatureHeader = await sign(body, "test-secret");
  const good = await authenticateAndParseWebhook({
    rawBody: body, requestUrl: "https://example.test/whatsapp-webhook",
    signatureHeader, verifyToken: undefined, appSecret: "test-secret",
  });
  if (!good.ok || good.statusEvents.length !== 2) throw new Error("authenticated batch lost statuses");
  const bad = await authenticateAndParseWebhook({
    rawBody: body, requestUrl: "https://example.test/whatsapp-webhook",
    signatureHeader: "sha256=invalid", verifyToken: undefined, appSecret: "test-secret",
  });
  if (bad.ok || bad.status !== 401) throw new Error("unauthenticated batch passed");
});

const click2ApiArgs = (extra: { headerToken?: string | null; query?: string }) => ({
  rawBody: encoder.encode('{"entry":[]}'),
  requestUrl: `https://example.test/functions/v1/whatsapp-webhook?source=click2api${extra.query ?? ""}`,
  signatureHeader: null,
  headerToken: extra.headerToken,
  verifyToken: "expected",
  appSecret: "unused",
});

Deno.test("Click2API header token authenticates without a URL token", async () => {
  const result = await authenticateAndParseWebhook(click2ApiArgs({ headerToken: "expected" }));
  if (!result.ok) throw new Error("valid header token was rejected");
});

Deno.test("Click2API wrong header token is rejected even when the URL token is correct", async () => {
  const result = await authenticateAndParseWebhook(
    click2ApiArgs({ headerToken: "wrong", query: "&token=expected" }),
  );
  if (result.ok || result.status !== 403) throw new Error("header token must not fall back to the URL token");
});

Deno.test("Click2API legacy URL token still works and missing token is rejected", async () => {
  const legacy = await authenticateAndParseWebhook(click2ApiArgs({ query: "&token=expected" }));
  if (!legacy.ok) throw new Error("legacy URL token regressed");
  const missing = await authenticateAndParseWebhook(click2ApiArgs({}));
  if (missing.ok || missing.status !== 403) throw new Error("missing token must fail closed");
});

Deno.test("Click2API header token is ignored for direct Meta requests", async () => {
  const result = await authenticateAndParseWebhook({
    rawBody: encoder.encode('{"entry":[]}'),
    requestUrl: "https://example.test/functions/v1/whatsapp-webhook",
    signatureHeader: null,
    headerToken: "expected",
    verifyToken: "expected",
    appSecret: "meta-secret",
  });
  if (result.ok || result.code !== "signature_missing") throw new Error("header token must not bypass Meta signature");
});

Deno.test("click2ApiHeaderToken reads X-Webhook-Token then Bearer", () => {
  const h = (init: Record<string, string>) => new Headers(init);
  if (click2ApiHeaderToken(h({ "x-webhook-token": " abc " })) !== "abc") throw new Error("x-webhook-token");
  if (click2ApiHeaderToken(h({ authorization: "Bearer xyz" })) !== "xyz") throw new Error("bearer");
  if (click2ApiHeaderToken(h({ authorization: "Basic xyz" })) !== null) throw new Error("non-bearer");
  if (click2ApiHeaderToken(h({})) !== null) throw new Error("none");
});

Deno.test("only an authenticated Click2API callback can bind a queue ID to a WhatsApp message ID", async () => {
  const queueId = "ABCDEF12-0000-0000-0000-000000000123";
  const rawBody = encoder.encode(JSON.stringify({
    message: { queue_id: queueId, message_status: "delivered" },
    response: { messages: [{ id: "wamid.synthetic-test" }] },
  }));
  const click2api = await authenticateAndParseWebhook({
    rawBody,
    requestUrl: "https://example.test/functions/v1/whatsapp-webhook?source=click2api",
    headerToken: "synthetic-token",
    signatureHeader: null,
    verifyToken: "synthetic-token",
    appSecret: undefined,
  });
  if (!click2api.ok || click2api.statusEvent?.click2apiQueueId !== queueId.toLowerCase()) {
    throw new Error("missing authenticated queue-to-message mapping");
  }
  const meta = await authenticateAndParseWebhook({
    rawBody,
    requestUrl: "https://example.test/functions/v1/whatsapp-webhook",
    signatureHeader: await sign(rawBody, "synthetic-secret"),
    verifyToken: undefined,
    appSecret: "synthetic-secret",
  });
  if (!meta.ok || meta.statusEvent?.click2apiQueueId !== undefined) {
    throw new Error("a non-Click2API callback supplied a queue mapping");
  }
});

Deno.test("authenticated Click2API Channel Webhook binds the confirmed queue/wamid pair without a status", async () => {
  const queueId = "68899eb7-3780-4a65-b340-6494b22f826b";
  const rawBody = encoder.encode(JSON.stringify({
    message: { queue_id: queueId },
    response: { messages: [{ id: "wamid.synthetic-bridge" }] },
  }));
  const args = {
    rawBody,
    requestUrl: "https://example.test/functions/v1/whatsapp-webhook?source=click2api",
    headerToken: "synthetic-token",
    signatureHeader: null,
    verifyToken: "synthetic-token",
    appSecret: undefined,
  };
  const result = await authenticateAndParseWebhook(args);
  if (!result.ok || result.statusEvents.length !== 1 ||
      result.statusEvent?.status !== "accepted" ||
      result.statusEvent.providerMessageId !== "wamid.synthetic-bridge" ||
      result.statusEvent.click2apiQueueId !== queueId) {
    throw new Error("statusless Channel Webhook bridge was not classified as mapping-only");
  }
  const unauthenticated = await authenticateAndParseWebhook({ ...args, headerToken: "wrong" });
  if (unauthenticated.ok) throw new Error("unauthenticated bridge was accepted");
  const meta = await authenticateAndParseWebhook({
    ...args,
    requestUrl: "https://example.test/functions/v1/whatsapp-webhook",
    signatureHeader: await sign(rawBody, "synthetic-secret"),
    appSecret: "synthetic-secret",
  });
  if (!meta.ok || meta.statusEvents.length !== 0) {
    throw new Error("non-Click2API bridge was accepted");
  }
});

Deno.test("authenticated Click2API queue-only receipt preserves UUID correlation", async () => {
  const queueId = "68899eb7-3780-4a65-b340-6494b22f826b";
  const result = await authenticateAndParseWebhook({
    rawBody: encoder.encode(JSON.stringify({
      message: { queue_id: queueId, message_status: "delivered" },
    })),
    requestUrl: "https://example.test/functions/v1/whatsapp-webhook?source=click2api",
    headerToken: "synthetic-token",
    signatureHeader: null,
    verifyToken: "synthetic-token",
    appSecret: undefined,
  });
  if (!result.ok || result.statusEvent?.providerMessageId !== queueId ||
      result.statusEvent.click2apiQueueId !== queueId ||
      result.statusEvent.status !== "delivered") {
    throw new Error("queue-only callback lost its authenticated identifier");
  }
});

Deno.test("non-UUID Click2API queue values keep wamid-only compatibility until real queue-ID traffic is observed", async () => {
  for (const queueId of ["q-1", "not-a-uuid", "", null, 123]) {
    const result = await authenticateAndParseWebhook({
      rawBody: encoder.encode(JSON.stringify({
        message: { queue_id: queueId, message_status: "read" },
        response: { messages: [{ id: "wamid.synthetic-existing" }] },
      })),
      requestUrl: "https://example.test/functions/v1/whatsapp-webhook?source=click2api",
      headerToken: "synthetic-token",
      signatureHeader: null,
      verifyToken: "synthetic-token",
      appSecret: undefined,
    });
    if (!result.ok || result.statusEvent?.providerMessageId !== "wamid.synthetic-existing" ||
        result.statusEvent.click2apiQueueId !== undefined) {
      throw new Error("non-UUID queue value must keep the legacy wamid-only path without a queue binding");
    }
  }
});

Deno.test("Click2API explicit queue rejects ambiguous and noncanonical message identities", async () => {
  const queueId = "68899eb7-3780-4a65-b340-6494b22f826b";
  for (const messages of [
    [{ id: "wamid.existing" }, { id: "wamid.other" }],
    [{ id: "opaque-existing" }],
    [{ id: " wamid.existing " }],
    [{ id: null }],
    [null],
    { id: "wamid.existing" },
  ]) {
    const result = await authenticateAndParseWebhook({
      rawBody: encoder.encode(JSON.stringify({
        message: { queue_id: queueId, message_status: "read" },
        response: { messages },
      })),
      requestUrl: "https://example.test/functions/v1/whatsapp-webhook?source=click2api",
      headerToken: "synthetic-token",
      signatureHeader: null,
      verifyToken: "synthetic-token",
      appSecret: undefined,
    });
    if (result.ok || result.status !== 400) {
      throw new Error("ambiguous explicit queue was allowed to downgrade");
    }
  }
});

Deno.test("Click2API rejects mixed nested and dedicated explicit-queue callbacks", async () => {
  const result = await authenticateAndParseWebhook({
    rawBody: encoder.encode(JSON.stringify({
      entry: [{ changes: [{ value: { statuses: [{ id: "wamid.existing", status: "read" }] } }] }],
      message: { queue_id: "68899eb7-3780-4a65-b340-6494b22f826b", message_status: "read" },
    })),
    requestUrl: "https://example.test/functions/v1/whatsapp-webhook?source=click2api",
    headerToken: "synthetic-token",
    signatureHeader: null,
    verifyToken: "synthetic-token",
    appSecret: undefined,
  });
  if (result.ok || result.status !== 400) throw new Error("mixed receipt shapes accepted");
});

Deno.test("a queued Click2API bridge keeps its queue-to-wamid mapping as a mapping-only accepted event", async () => {
  const queueId = "68899eb7-3780-4a65-b340-6494b22f826b";
  const result = await authenticateAndParseWebhook({
    rawBody: encoder.encode(JSON.stringify({
      message: { queue_id: queueId, message_status: "queued" },
      response: { messages: [{ id: "wamid.synthetic-queued" }] },
    })),
    requestUrl: "https://example.test/functions/v1/whatsapp-webhook?source=click2api",
    headerToken: "synthetic-token",
    signatureHeader: null,
    verifyToken: "synthetic-token",
    appSecret: undefined,
  });
  if (!result.ok || result.statusEvents.length !== 1 || result.statusEvent?.status !== "accepted" ||
      result.statusEvent.providerMessageId !== "wamid.synthetic-queued" ||
      result.statusEvent.click2apiQueueId !== queueId) {
    throw new Error("queued bridge must survive as one accepted mapping-only event carrying both identifiers");
  }
});
