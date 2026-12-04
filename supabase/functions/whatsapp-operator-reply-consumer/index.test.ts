import { boundedMaxReplies } from "./index.ts";
import {
  consumeAvailableReplies,
  dispatchClaimedOperatorReply,
} from "../_shared/whatsappOperatorReplyDispatch.ts";

function assertEquals(actual: unknown, expected: unknown, message: string) {
  if (actual !== expected) {
    throw new Error(
      `${message}: expected=${String(expected)} actual=${String(actual)}`,
    );
  }
}

Deno.test("operator-reply consumer defaults to a bounded two-reply tick", () => {
  assertEquals(boundedMaxReplies(undefined), 2, "missing max_replies defaults");
  assertEquals(boundedMaxReplies("5"), 2, "non-numeric max_replies defaults");
  assertEquals(boundedMaxReplies(2.5), 2, "non-integer max_replies defaults");
});

Deno.test("operator-reply consumer clamps requested work to one through five replies", () => {
  assertEquals(boundedMaxReplies(-10), 1, "negative value clamps to one");
  assertEquals(boundedMaxReplies(0), 1, "zero clamps to one");
  assertEquals(boundedMaxReplies(1), 1, "one is accepted");
  assertEquals(boundedMaxReplies(3), 3, "in-range request is accepted");
  assertEquals(boundedMaxReplies(5), 5, "upper bound is accepted");
  assertEquals(boundedMaxReplies(99), 5, "large request clamps to five");
});

Deno.test("operator-reply consumer does not claim work when provider credentials are absent", async () => {
  const previousKey = Deno.env.get("CLICK2API_API_KEY");
  Deno.env.delete("CLICK2API_API_KEY");
  let rpcCalled = false;
  const fakeAdmin = {
    rpc() {
      rpcCalled = true;
      throw new Error("rpc must not be called without provider credentials");
    },
  };

  try {
    const result = await consumeAvailableReplies(
      fakeAdmin as never,
      "test-worker",
      2,
    );
    assertEquals(
      result.success,
      false,
      "missing provider credentials fail closed",
    );
    assertEquals(
      result.idle,
      true,
      "missing provider credentials leave queue idle",
    );
    assertEquals(
      result.processed,
      0,
      "missing provider credentials process nothing",
    );
    assertEquals(
      result.failed,
      1,
      "missing provider credentials report one configuration failure",
    );
    assertEquals(rpcCalled, false, "consumer must not claim an outbox row");
  } finally {
    if (previousKey == null) Deno.env.delete("CLICK2API_API_KEY");
    else Deno.env.set("CLICK2API_API_KEY", previousKey);
  }
});

Deno.test("HTTP_401 terminates the current consumer tick after one terminal failure", async () => {
  const previousKey = Deno.env.get("CLICK2API_API_KEY");
  const previousToken = Deno.env.get("CLICK2API_ACCESS_TOKEN");
  const originalFetch = globalThis.fetch;
  let providerCalls = 0;
  let claims = 0;
  let failedWrites = 0;
  Deno.env.set("CLICK2API_API_KEY", "FIXTURE_NOT_A_LIVE_CREDENTIAL");
  Deno.env.delete("CLICK2API_ACCESS_TOKEN");

  // No real HTTP request can escape this test: all fetch calls are intercepted.
  globalThis.fetch = (_input, _init) => {
    providerCalls += 1;
    return Promise.resolve(
      new Response(
        JSON.stringify({ success: false, error: "token invalidated" }),
        {
          status: 401,
          headers: { "content-type": "application/json" },
        },
      ),
    );
  };
  const fakeAdmin = {
    rpc(name: string, args: Record<string, unknown>) {
      if (name === "begin_click2api_whatsapp_operator_reply_send") {
        return { data: true, error: null };
      }
      if (name === "claim_whatsapp_operator_reply") {
        claims += 1;
        return {
          data: {
            id: "00000000-0000-4000-8000-000000000011",
            lease_token: "00000000-0000-4000-8000-000000000012",
            message_type: "TEXT",
            recipient_phone_e164: "+15555550123",
            message_body: "Consented synthetic test; never sent",
            template_name: null,
            template_language: null,
            message_origin: "STAFF",
            status: "SENDING",
          },
          error: null,
        };
      }
      if (name === "fail_whatsapp_operator_reply") {
        failedWrites += 1;
        assertEquals(args.p_error_code, "HTTP_401", "provider rejection code");
        assertEquals(
          args.p_acceptance_unknown,
          false,
          "rejection is not an unknown acceptance",
        );
        return { data: { status: "FAILED_FINAL" }, error: null };
      }
      throw new Error("Unexpected RPC: " + name);
    },
  };
  try {
    const result = await consumeAvailableReplies(
      fakeAdmin as never,
      "test-worker",
      5,
    );
    assertEquals(
      result.success,
      false,
      "authentication rejection fails the batch",
    );
    assertEquals(result.processed, 0, "no provider message is accepted");
    assertEquals(result.failed, 1, "one terminal failure counted");
    assertEquals(
      JSON.stringify(result.errors),
      '["FAILED_FINAL"]',
      "persisted terminal status is reported",
    );
    assertEquals(
      claims,
      1,
      "a second recipient must not be claimed after HTTP 401",
    );
    assertEquals(failedWrites, 1, "the failed row is recorded exactly once");
    assertEquals(providerCalls, 1, "a second provider request must not occur");
  } finally {
    globalThis.fetch = originalFetch;
    if (previousKey == null) Deno.env.delete("CLICK2API_API_KEY");
    else Deno.env.set("CLICK2API_API_KEY", previousKey);
    if (previousToken == null) Deno.env.delete("CLICK2API_ACCESS_TOKEN");
    else Deno.env.set("CLICK2API_ACCESS_TOKEN", previousToken);
  }
});

Deno.test("Click2API redirect does not forward credentials, retry, or claim another recipient", async () => {
  const previousKey = Deno.env.get("CLICK2API_API_KEY");
  const previousToken = Deno.env.get("CLICK2API_ACCESS_TOKEN");
  const originalFetch = globalThis.fetch;
  let providerCalls = 0;
  let claims = 0;
  let quarantineWrites = 0;
  Deno.env.set("CLICK2API_API_KEY", "REDIRECT_TEST_KEY_NOT_REAL");
  Deno.env.set("CLICK2API_ACCESS_TOKEN", "REDIRECT_TEST_TOKEN_NOT_REAL");

  // The synthetic response advertises an untrusted second host. The fetch
  // stub must see redirect: manual so the real runtime never follows it.
  globalThis.fetch = (_input, init) => {
    providerCalls += 1;
    assertEquals(init?.redirect, "manual", "redirect following disabled");
    const headers = new Headers(init?.headers);
    assertEquals(
      headers.get("apikey"),
      "REDIRECT_TEST_KEY_NOT_REAL",
      "single intended host gets the API key",
    );
    assertEquals(
      headers.get("Authorization"),
      "Bearer REDIRECT_TEST_TOKEN_NOT_REAL",
      "single intended host gets Bearer",
    );
    return Promise.resolve(
      new Response(
        JSON.stringify({
          messages: [{ id: "wamid.FORGED_REDIRECT_ACCEPTANCE" }],
          echo: "SYNTHETIC_SECRET_MUST_NOT_BE_LOGGED",
        }),
        {
          status: 302,
          headers: { location: "https://untrusted.example/steal-headers" },
        },
      ),
    );
  };

  const fakeAdmin = {
    rpc(name: string, args: Record<string, unknown>) {
      if (name === "begin_click2api_whatsapp_operator_reply_send") {
        return { data: true, error: null };
      }
      if (name === "claim_whatsapp_operator_reply") {
        claims += 1;
        return {
          data: {
            id: "00000000-0000-4000-8000-000000000021",
            lease_token: "00000000-0000-4000-8000-000000000022",
            message_type: "TEXT",
            recipient_phone_e164: "+15555550123",
            message_body: "Synthetic redirect fixture; never sent",
            template_name: null,
            template_language: null,
            message_origin: "STAFF",
            status: "SENDING",
          },
          error: null,
        };
      }
      if (name === "fail_whatsapp_operator_reply") {
        quarantineWrites += 1;
        assertEquals(
          args.p_error_code,
          "HTTP_302_REDIRECT_BLOCKED",
          "redirect reason is non-secret",
        );
        assertEquals(
          args.p_acceptance_unknown,
          true,
          "redirect must be quarantined",
        );
        assertEquals(
          args.p_error_detail,
          "Click2API redirect blocked; provider acceptance unconfirmed",
          "no redirected body or echoed credential may enter provider audit",
        );
        return { data: { status: "ACCEPTANCE_UNKNOWN" }, error: null };
      }
      throw new Error("Unexpected RPC: " + name);
    },
  };

  try {
    const result = await consumeAvailableReplies(
      fakeAdmin as never,
      "redirect-test-worker",
      5,
    );
    assertEquals(result.success, false, "redirect cannot be a successful send");
    assertEquals(result.processed, 0, "no provider acceptance recorded");
    assertEquals(result.failed, 1, "one quarantined message");
    assertEquals(
      JSON.stringify(result.errors),
      '["ACCEPTANCE_UNKNOWN"]',
      "unknown acceptance is non-retryable",
    );
    assertEquals(providerCalls, 1, "no redirected or repeat provider request");
    assertEquals(claims, 1, "no second recipient claimed after redirect");
    assertEquals(quarantineWrites, 1, "one lease-preserving quarantine write");
  } finally {
    globalThis.fetch = originalFetch;
    if (previousKey == null) Deno.env.delete("CLICK2API_API_KEY");
    else Deno.env.set("CLICK2API_API_KEY", previousKey);
    if (previousToken == null) Deno.env.delete("CLICK2API_ACCESS_TOKEN");
    else Deno.env.set("CLICK2API_ACCESS_TOKEN", previousToken);
  }
});

Deno.test("a failing redirect quarantine RPC stops the tick and preserves FAIL_PROVIDER", async () => {
  const previousKey = Deno.env.get("CLICK2API_API_KEY");
  const previousToken = Deno.env.get("CLICK2API_ACCESS_TOKEN");
  const originalFetch = globalThis.fetch;
  Deno.env.set("CLICK2API_API_KEY", "SYNTHETIC_REDIRECT_KEY");
  Deno.env.delete("CLICK2API_ACCESS_TOKEN");

  try {
    for (const failureMode of ["returned-error", "rejected-promise"] as const) {
      let claims = 0;
      let providerCalls = 0;
      let quarantineWrites = 0;
      globalThis.fetch = (_input, init) => {
        providerCalls += 1;
        assertEquals(init?.redirect, "manual", "redirect never followed");
        return Promise.resolve(
          new Response(null, {
            status: 302,
            headers: { location: "https://untrusted.example/redirect" },
          }),
        );
      };

      const fakeAdmin = {
        rpc(name: string, args: Record<string, unknown>) {
          if (name === "begin_click2api_whatsapp_operator_reply_send") {
            return { data: true, error: null };
          }
          if (name === "claim_whatsapp_operator_reply") {
            claims += 1;
            // Any second claim signals the fail-closed regression.
            if (claims > 1) {
              throw new Error("A second recipient must not be claimed");
            }
            return {
              data: {
                id: "00000000-0000-4000-8000-000000000031",
                lease_token: "00000000-0000-4000-8000-000000000032",
                message_type: "TEXT",
                recipient_phone_e164: "+15555550123",
                message_body: "Synthetic only; not sent",
                template_name: null,
                template_language: null,
                message_origin: "STAFF",
                status: "SENDING",
              },
              error: null,
            };
          }
          if (name === "fail_whatsapp_operator_reply") {
            quarantineWrites += 1;
            assertEquals(
              args.p_error_code,
              "HTTP_302_REDIRECT_BLOCKED",
              "original redirect error retained",
            );
            assertEquals(
              args.p_acceptance_unknown,
              true,
              "failed quarantine remains acceptance-unknown",
            );
            return failureMode === "rejected-promise"
              ? Promise.reject(new Error("Synthetic database connection loss"))
              : {
                data: null,
                error: { message: "Synthetic quarantine RPC failure" },
              };
          }
          throw new Error("Unexpected RPC: " + name);
        },
      };

      const result = await consumeAvailableReplies(
        fakeAdmin as never,
        "redirect-quarantine-failure-worker",
        5,
      );
      assertEquals(result.success, false, "failed quarantine fails closed");
      assertEquals(result.processed, 0, "no successful send");
      assertEquals(result.failed, 1, "quarantine failure counted once");
      assertEquals(
        JSON.stringify(result.errors),
        '["FAIL_PROVIDER"]',
        "original RPC failure code must be reported",
      );
      assertEquals(claims, 1, "no additional recipient claim");
      assertEquals(providerCalls, 1, "no additional provider request");
      assertEquals(quarantineWrites, 1, "no repeated quarantine write");
    }
  } finally {
    globalThis.fetch = originalFetch;
    if (previousKey == null) Deno.env.delete("CLICK2API_API_KEY");
    else Deno.env.set("CLICK2API_API_KEY", previousKey);
    if (previousToken == null) Deno.env.delete("CLICK2API_ACCESS_TOKEN");
    else Deno.env.set("CLICK2API_ACCESS_TOKEN", previousToken);
  }
});

Deno.test("Click2API acceptance stores the callback message ID and real HTTP status when a queue ID is also present", async () => {
  const previousKey = Deno.env.get("CLICK2API_API_KEY");
  const originalFetch = globalThis.fetch;
  const queueId = "00000000-0000-4000-8000-000000000062";
  const messageId = "opaque-provider-message";
  const row = {
    id: "00000000-0000-4000-8000-000000000060",
    lease_token: "00000000-0000-4000-8000-000000000061",
    message_type: "TEXT",
    recipient_phone_e164: "+15555550123",
    message_body: "Synthetic fixture",
    template_name: null,
    template_language: null,
    message_origin: "STAFF",
    status: "SENDING",
  };
  Deno.env.set("CLICK2API_API_KEY", "FIXTURE_NOT_A_LIVE_CREDENTIAL");
  try {
    const cases = [
      {
        body: {
          response: { messages: [{ id: messageId }] },
          queue_id: queueId,
        },
        expectedId: messageId,
      },
      {
        body: {
          message: { queue_id: queueId },
          response: { messages: [{ id: "wamid.synthetic-dual" }] },
        },
        expectedId: "wamid.synthetic-dual",
      },
      { body: { queue_id: queueId }, expectedId: queueId },
      // Exact queued send API response confirmed by Click2API support.
      { body: { message: { queue_id: queueId } }, expectedId: queueId },
    ];
    for (const { body, expectedId } of cases) {
      globalThis.fetch = () =>
        Promise.resolve(Response.json(body, { status: 202 }));
      let completions = 0;
      const fakeAdmin = {
        rpc(name: string, args: Record<string, unknown>) {
          if (name === "begin_click2api_whatsapp_operator_reply_send") {
            return { data: true, error: null };
          }
          assertEquals(
            name,
            "complete_click2api_whatsapp_operator_reply",
            "acceptance RPC",
          );
          assertEquals(
            args.p_provider_message_id,
            expectedId,
            "stored callback ID",
          );
          assertEquals(args.p_http_status, 202, "actual Click2API HTTP status");
          assertEquals(
            args.p_click2api_queue_id,
            queueId,
            "retained queue identity alongside selected provider ID",
          );
          completions += 1;
          return { data: { status: "ACCEPTED" }, error: null };
        },
      };
      const result = await dispatchClaimedOperatorReply(
        fakeAdmin as never,
        row,
      );
      assertEquals(
        result.provider_message_id,
        expectedId,
        "returned callback ID",
      );
      assertEquals(completions, 1, "acceptance is recorded once");
    }
  } finally {
    globalThis.fetch = originalFetch;
    if (previousKey == null) Deno.env.delete("CLICK2API_API_KEY");
    else Deno.env.set("CLICK2API_API_KEY", previousKey);
  }
});

Deno.test("2xx completion conflict is acceptance-unknown and stops the tick", async () => {
  const previousKey = Deno.env.get("CLICK2API_API_KEY");
  const originalFetch = globalThis.fetch;
  Deno.env.set("CLICK2API_API_KEY", "SYNTHETIC_COMPLETION_KEY");
  try {
    for (const mode of ["conflict", "transport", "quarantine-fails"] as const) {
      let claims = 0;
      let sends = 0;
      let quarantines = 0;
      globalThis.fetch = () => {
        sends += 1;
        return Promise.resolve(Response.json({
          message: { queue_id: "00000000-0000-4000-8000-000000000062" },
          response: { messages: [{ id: "wamid.synthetic-dual" }] },
        }, { status: 202 }));
      };
      const admin = {
        rpc(name: string, args: Record<string, unknown>) {
          if (name === "begin_click2api_whatsapp_operator_reply_send") {
            return { data: true, error: null };
          }
          if (name === "claim_whatsapp_operator_reply") {
            claims += 1;
            if (claims > 1) throw new Error("second claim");
            return {
              data: {
                id: "00000000-0000-4000-8000-000000000060",
                lease_token: "00000000-0000-4000-8000-000000000061",
                message_type: "TEXT",
                recipient_phone_e164: "+15555550123",
                message_body: "Synthetic fixture",
                message_origin: "STAFF",
                status: "SENDING",
              },
              error: null,
            };
          }
          if (name === "complete_click2api_whatsapp_operator_reply") {
            if (mode === "transport") {
              return Promise.reject(new Error("synthetic transport failure"));
            }
            return {
              data: null,
              error: { message: "WA5_PROVIDER_ID_CONFLICT" },
            };
          }
          if (name === "fail_whatsapp_operator_reply") {
            quarantines += 1;
            assertEquals(args.p_acceptance_unknown, true, "no retry");
            assertEquals(
              String(args.p_error_detail).includes(
                mode === "transport"
                  ? "synthetic transport failure"
                  : "WA5_PROVIDER_ID_CONFLICT",
              ),
              true,
              "quarantine retains the completion failure cause",
            );
            assertEquals(
              args.p_error_code,
              "PROVIDER_ACCEPTANCE_COMPLETION_FAILED",
              "bounded error code",
            );
            return mode === "quarantine-fails"
              ? { data: null, error: { message: "synthetic write failure" } }
              : { data: { status: "ACCEPTANCE_UNKNOWN" }, error: null };
          }
          throw new Error("unexpected RPC");
        },
      };
      const result = await consumeAvailableReplies(
        admin as never,
        "fixture",
        5,
      );
      assertEquals(result.success, false, "acceptance not certified");
      assertEquals(claims, 1, "stop further claims");
      assertEquals(sends, 1, "no repeat HTTP request");
      assertEquals(quarantines, 1, "quarantine attempted exactly once");
      assertEquals(
        JSON.stringify(result.errors),
        mode === "quarantine-fails"
          ? '["FAIL_ACCEPTANCE_UNKNOWN"]'
          : '["ACCEPTANCE_UNKNOWN"]',
        "honest failure evidence",
      );
    }
  } finally {
    globalThis.fetch = originalFetch;
    if (previousKey == null) Deno.env.delete("CLICK2API_API_KEY");
    else Deno.env.set("CLICK2API_API_KEY", previousKey);
  }
});

Deno.test("all ambiguous acceptance outcomes stop the batch after one claim", async () => {
  const previousKey = Deno.env.get("CLICK2API_API_KEY");
  const originalFetch = globalThis.fetch;
  Deno.env.set("CLICK2API_API_KEY", "SYNTHETIC_AMBIGUITY_KEY");
  try {
    for (
      const mode of [
        "conflicting-queues",
        "missing-id",
        "network",
        "network-rpc-fails",
      ] as const
    ) {
      let claims = 0;
      let sends = 0;
      let quarantines = 0;
      globalThis.fetch = () => {
        sends += 1;
        if (mode.startsWith("network")) {
          return Promise.reject(new Error("synthetic network timeout"));
        }
        return Promise.resolve(Response.json(
          mode === "missing-id" ? {} : {
            queue_id: "00000000-0000-4000-8000-000000000062",
            message: { queue_id: "00000000-0000-4000-8000-000000000063" },
            response: { messages: [{ id: "wamid.synthetic-conflict" }] },
          },
          { status: 202 },
        ));
      };
      const admin = {
        rpc(name: string, args: Record<string, unknown>) {
          if (name === "begin_click2api_whatsapp_operator_reply_send") {
            return { data: true, error: null };
          }
          if (name === "claim_whatsapp_operator_reply") {
            claims += 1;
            return {
              data: {
                id: "00000000-0000-4000-8000-000000000060",
                lease_token: "00000000-0000-4000-8000-000000000061",
                recipient_phone_e164: "+15555550123",
                message_body: "Synthetic fixture",
                message_type: "TEXT",
                message_origin: "STAFF",
                status: "SENDING",
              },
              error: null,
            };
          }
          if (name === "fail_whatsapp_operator_reply") {
            quarantines += 1;
            assertEquals(args.p_acceptance_unknown, true, "uncertain send");
            return mode === "network-rpc-fails"
              ? {
                data: null,
                error: { message: "synthetic quarantine failure" },
              }
              : { data: { status: "ACCEPTANCE_UNKNOWN" }, error: null };
          }
          throw new Error("unexpected acceptance RPC");
        },
      };
      const result = await consumeAvailableReplies(
        admin as never,
        "fixture",
        5,
      );
      assertEquals(result.success, false, "ambiguous acceptance is a failure");
      assertEquals(result.processed, 0, "no certified send");
      assertEquals(result.failed, 1, "one failure");
      assertEquals(claims, 1, "no subsequent claim");
      assertEquals(sends, 1, "no subsequent request");
      assertEquals(quarantines, 1, "one quarantine attempt");
    }
  } finally {
    globalThis.fetch = originalFetch;
    if (previousKey == null) Deno.env.delete("CLICK2API_API_KEY");
    else Deno.env.set("CLICK2API_API_KEY", previousKey);
  }
});

Deno.test("a missing or uncertain durable send fence prevents any provider request", async () => {
  const previousKey = Deno.env.get("CLICK2API_API_KEY");
  const originalFetch = globalThis.fetch;
  Deno.env.set("CLICK2API_API_KEY", "SYNTHETIC_FENCE_FIXTURE");
  let sends = 0;
  globalThis.fetch = () => {
    sends += 1;
    return Promise.resolve(Response.json({}));
  };
  try {
    for (const mode of ["false", "rpc-error", "transport"] as const) {
      let calls = 0;
      const admin = {
        rpc(name: string) {
          calls += 1;
          assertEquals(
            name,
            "begin_click2api_whatsapp_operator_reply_send",
            "only fence RPC is permitted",
          );
          if (mode === "transport") {
            return Promise.reject(
              new Error("synthetic fence acknowledgement lost"),
            );
          }
          return mode === "false"
            ? { data: false, error: null }
            : { data: null, error: { message: "fence denied" } };
        },
      };
      let denied = false;
      try {
        await dispatchClaimedOperatorReply(admin as never, {
          id: "fixture",
          lease_token: "fixture-lease",
          message_type: "TEXT",
          recipient_phone_e164: "+15555550123",
          message_body: "Synthetic fixture",
          template_name: null,
          template_language: null,
          message_origin: "STAFF",
          status: "SENDING",
        });
      } catch {
        denied = true;
      }
      assertEquals(denied, true, "fence failure aborts dispatch");
      assertEquals(calls, 1, "fence attempted once");
      assertEquals(sends, 0, "no external request");
    }
  } finally {
    globalThis.fetch = originalFetch;
    if (previousKey == null) Deno.env.delete("CLICK2API_API_KEY");
    else Deno.env.set("CLICK2API_API_KEY", previousKey);
  }
});
