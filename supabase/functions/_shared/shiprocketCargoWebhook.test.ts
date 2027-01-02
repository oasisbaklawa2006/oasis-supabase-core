import { handleShiprocketCargoWebhook, type StoreEvent } from "./shiprocketCargoWebhook.ts";

const SECRET = "test-webhook-secret-0123456789";

function check(actual: unknown, expected: unknown) {
  if (actual !== expected) throw new Error(`expected ${expected}, got ${actual}`);
}

const request = (path: string, auth: string, body = '{"awb":"1"}') =>
  new Request(`https://example.test/shiprocket-cargo-webhook/${path}`, {
    method: "POST",
    headers: { authorization: auth },
    body,
  });

function recorder() {
  const rows: Parameters<StoreEvent>[0][] = [];
  const store: StoreEvent = (event) => {
    rows.push(event);
    return Promise.resolve({ error: null });
  };
  return { rows, store };
}

Deno.test("stores an authenticated event on each stream", async () => {
  const { rows, store } = recorder();
  for (const path of ["shipment", "tracking", "pod"]) {
    check((await handleShiprocketCargoWebhook(request(path, SECRET), SECRET, store)).status, 200);
  }
  check((await handleShiprocketCargoWebhook(request("pod", `Bearer ${SECRET}`), SECRET, store)).status, 200);
  check(rows.map((r) => r.stream).join(","), "shipment,tracking,pod,pod");
  check(rows[0].bodySha256.length, 64);
});

Deno.test("writes nothing when the request is not trusted or not readable", async () => {
  const { rows, store } = recorder();
  const status = async (req: Request, secret = SECRET) =>
    (await handleShiprocketCargoWebhook(req, secret, store)).status;
  check(await status(request("pod", "")), 401);
  check(await status(request("pod", "Bearer wrong")), 401);
  check(await status(request("pod", SECRET), ""), 503);
  check(await status(request("pod", "short"), "short"), 503);
  check(await status(request("other", SECRET)), 404);
  check(await status(request("pod", SECRET, "not json")), 400);
  check(await status(request("pod", SECRET, `"${"x".repeat(300 * 1024)}"`)), 413);
  check(rows.length, 0);
});

Deno.test("reports a failed write so the event is not treated as delivered", async () => {
  const res = await handleShiprocketCargoWebhook(
    request("tracking", SECRET),
    SECRET,
    () => Promise.resolve({ error: { message: "down" } }),
  );
  check(res.status, 500);
});
