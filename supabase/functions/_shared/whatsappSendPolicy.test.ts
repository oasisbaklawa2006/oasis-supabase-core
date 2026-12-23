import { whatsappSendBlock } from "./whatsappSendPolicy.ts";

function assertEquals(actual: unknown, expected: unknown, label: string) {
  if (actual !== expected) {
    throw new Error(
      `${label}: expected=${String(expected)} actual=${String(actual)}`,
    );
  }
}
const client = (result: unknown) => ({ rpc: () => Promise.resolve(result) });

Deno.test("an explicit null permits the send", async () => {
  assertEquals(
    await whatsappSendBlock(
      client({ data: null, error: null }),
      "919800000000",
    ),
    null,
    "permitted",
  );
});

Deno.test("Core block reasons are returned unchanged", async () => {
  for (const reason of ["WA_CONTACT_OPTED_OUT", "WA_SERVICE_WINDOW_CLOSED"]) {
    assertEquals(
      await whatsappSendBlock(
        client({ data: reason, error: null }),
        "919800000000",
      ),
      reason,
      reason,
    );
  }
});

Deno.test("an error, a missing value or an exception refuses the send", async () => {
  const clients = [
    client({ data: null, error: { message: "function not found" } }),
    client({ error: null }),
    client({ data: null }),
    client({ data: null, error: false }),
    client({ data: false, error: null }),
    client({ data: "", error: null }),
    client(null),
    {
      rpc: () => {
        throw new Error("synchronous RPC error");
      },
    },
    { rpc: () => Promise.reject(new Error("network")) },
  ];
  for (const candidate of clients) {
    assertEquals(
      await whatsappSendBlock(candidate, "919800000000"),
      "WA_SEND_POLICY_UNAVAILABLE",
      "fail closed",
    );
  }
});

Deno.test("every direct sender checks the policy before the provider call", async () => {
  const senders: Array<[string, string]> = [
    ["send-whatsapp", "await sendViaClick2API(apiPhone"],
    ["notify-event", "() => sendWhatsAppViaClick2API(to, {"],
    ["generate-bi-monthly-ledger", "await fetch("],
    ["generate-rescue-ledger", "await fetch("],
  ];
  for (const [slug, providerCall] of senders) {
    const source = await Deno.readTextFile(
      new URL(`../${slug}/index.ts`, import.meta.url),
    );
    const check = source.indexOf("await whatsappSendBlock(");
    const send = source.indexOf(providerCall);
    if (check < 0 || send < 0 || check > send) {
      throw new Error(`${slug} can reach the provider without the policy`);
    }
  }
});
