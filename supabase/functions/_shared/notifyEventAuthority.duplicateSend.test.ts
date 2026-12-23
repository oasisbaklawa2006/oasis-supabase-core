import {
  providerAcceptanceUnknown,
  sendWithSafeFallback,
} from "./notifyEventAuthority.ts";

const assertEquals = (actual: unknown, expected: unknown, label: string) => {
  if (JSON.stringify(actual) !== JSON.stringify(expected)) {
    throw new Error(
      `${label}: expected ${JSON.stringify(expected)}, got ${
        JSON.stringify(actual)
      }`,
    );
  }
};

type Result = { ok: boolean; acceptanceUnknown?: boolean };

async function secondSends(first: Result): Promise<number> {
  let sends = 0;
  await sendWithSafeFallback(
    () => Promise.resolve(first),
    () => {
      sends += 1;
      return Promise.resolve({ ok: true });
    },
  );
  return sends;
}

Deno.test("only a client-error reply is a definite refusal", () => {
  for (const status of [400, 401, 403, 404, 422, 429]) {
    assertEquals(providerAcceptanceUnknown(status), false, `HTTP ${status}`);
  }
  for (const status of [301, 307, 408, 409, 500, 502, 503, 504]) {
    assertEquals(providerAcceptanceUnknown(status), true, `HTTP ${status}`);
  }
});

Deno.test("the second provider is used only after a definite refusal", async () => {
  assertEquals(await secondSends({ ok: false }), 1, "refused");
  assertEquals(await secondSends({ ok: true }), 0, "sent");
  assertEquals(
    await secondSends({ ok: false, acceptanceUnknown: true }),
    0,
    "timed out",
  );
});

Deno.test("an unknown approval outcome is quarantined before the retry path", async () => {
  const source = await Deno.readTextFile(
    new URL("../notify-event/index.ts", import.meta.url),
  );
  const dispatch = source.slice(
    source.indexOf("async function dispatchApproval("),
  );
  const unknown = dispatch.indexOf("} else if (provider.acceptanceUnknown) {");
  const retry = dispatch.indexOf('admin.rpc("fail_notification_v1"');
  if (unknown < 0 || retry < 0 || unknown > retry) {
    throw new Error("an unknown outcome can reach the automatic retry");
  }
  const claimable = dispatch.slice(
    dispatch.indexOf("const claimable ="),
    dispatch.indexOf("if (!claimable)"),
  );
  assertEquals(claimable.includes("quarantined"), false, "never claimed again");
});
