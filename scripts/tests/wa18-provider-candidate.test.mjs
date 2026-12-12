// Transport-only fixtures: no database, real receipts, or provider acceptance.
import test from "node:test";
import assert from "node:assert/strict";
import { createHash, createHmac } from "node:crypto";
import { createWa18Provider } from "../wa18-provider-candidate/transport.mjs";
import { createWa18RpcAuthority } from "../wa18-provider-candidate/rpc-authority.mjs";

const origin = "https://wa18-provider.invalid";
const secret = "offline-fixture-only-never-provision-123456";
const order = "11111111-1111-4111-8111-111111111111";
const reference = "22222222-2222-4222-8222-222222222222";
const key = "barcode_app|dispatch_gate|CTN-SO-2026-0001|" + order;
const payload = {
  source_app: "barcode_app", scan_type: "dispatch_gate", verification_type: "gate_check",
  entity_type: "order", order_id: order, order_number: "SO-2026-0001",
  barcode_value: "CTN-SO-2026-0001", expected_barcode: "CTN-SO-2026-0001",
  verification_status: "verified", scan_source: "barcode_app_gate_scan", contract_version: "1.0",
};
const encode = (k, p) => JSON.stringify({ idempotency_key: k, payload: p }, (_name, value) =>
  value && typeof value === "object" && !Array.isArray(value)
    ? Object.fromEntries(Object.entries(value).sort(([a], [b]) => a < b ? -1 : a > b ? 1 : 0))
    : value);
const raw = encode(key, payload);
const read = JSON.stringify({ action: "readback", idempotency_key: key });
const sign = data => createHmac("sha256", secret).update(data).digest("hex");
const digest = data => createHash("sha256").update(data).digest("hex");
const ingestPath = "/wa18/ingest", readPath = "/wa18/readback";
function request(path, body, signature = undefined, method = "POST") {
  const bytes = Buffer.from(body);
  const input = path === ingestPath ? bytes : Buffer.concat([Buffer.from("POST\n" + path + "\n"), bytes]);
  return new Request(origin + path, { method,
    headers: { "content-type": "application/json", "x-oasis-signature": signature ?? sign(input) },
    ...(method === "POST" ? { body: bytes } : {}),
  });
}
function fixture() {
  const entries = new Map();
  const calls = { commits: 0, reads: 0, effects: 0 };
  const authority = {
    async commit({ key, ingestDigest }) {
      calls.commits++;
      const old = entries.get(key);
      if (old) return old.ingest_sha256 === ingestDigest
        ? { kind: "committed", receipt: old } : { kind: "conflict" };
      const receipt = { idempotency_key: key, central_reference: reference,
        submitted_at: "2026-12-12T00:00:00.123456Z", ingest_sha256: ingestDigest };
      entries.set(key, receipt);
      calls.effects++;
      return { kind: "committed", receipt };
    },
    async readback(key) {
      calls.reads++;
      const receipt = entries.get(key);
      return receipt ? { kind: "committed", receipt } : { kind: "missing" };
    },
  };
  return { calls, authority, handle: createWa18Provider({ origin, secret, authority }) };
}
async function verify(response) {
  assert.equal(response.status, 200);
  const bytes = Buffer.from(await response.arrayBuffer());
  assert.equal(response.headers.get("x-central-signature"), sign(bytes));
  assert.equal(response.headers.get("cache-control"), "no-store");
  return JSON.parse(bytes.toString("utf8"));
}
test("exact raw HMAC, digest, stable receipt and separately invoked readback", async () => {
  const { calls, handle } = fixture();
  const first = await verify(await handle(request(ingestPath, raw)));
  assert.deepEqual(first, { status: "submitted", idempotency_key: key, central_reference: reference,
    submitted_at: "2026-12-12T00:00:00.123456Z", ingest_sha256: digest(raw) });
  assert.deepEqual(await verify(await handle(request(readPath, read))), first);
  assert.deepEqual(calls, { commits: 1, reads: 1, effects: 1 });
});
test("concurrent HTTP requests delegate to a single fixture effect; not DB concurrency certification", async () => {
  const { calls, handle } = fixture();
  const receipts = await Promise.all(Array.from({ length: 8 }, async () =>
    verify(await handle(request(ingestPath, raw)))));
  assert.ok(receipts.every(r => JSON.stringify(r) === JSON.stringify(receipts[0])));
  assert.equal(calls.effects, 1);
  assert.deepEqual(await verify(await handle(request(readPath, read))), receipts[0]);
});
test("changed canonical body for same key returns conflict and original readback", async () => {
  const { handle, calls } = fixture();
  const first = await verify(await handle(request(ingestPath, raw)));
  const changed = { ...payload }; delete changed.contract_version;
  const conflict = await handle(request(ingestPath, encode(key, changed)));
  assert.equal(conflict.status, 409);
  assert.equal(conflict.headers.has("x-central-signature"), false);
  assert.deepEqual(await verify(await handle(request(readPath, read))), first);
  assert.equal(calls.effects, 1);
});
test("missing or invalid HMAC and cross-operation signature never invoke authority", async () => {
  const { handle, calls } = fixture();
  for (const response of [
    await handle(request(ingestPath, raw, "")),
    await handle(request(ingestPath, raw, "0".repeat(64))),
    await handle(request(readPath, read, sign(read))),
    await handle(request(readPath, read, sign("POST\n/other\n" + read))),
    await handle(request(ingestPath, raw, sign(raw + " "))),
  ]) assert.equal(response.status, 401);
  assert.deepEqual(calls, { commits: 0, reads: 0, effects: 0 });
});
test("noncanonical payload, duplicate field, invalid key, and unknown fields denied", async () => {
  const { handle, calls } = fixture();
  for (const body of [
    raw + " ", raw.replace('{"idempotency_key":', '{"idempotency_key":"duplicate","idempotency_key":'),
    encode(key + "\n", { ...payload, order_id: order + "\n" }),
    encode(key, { ...payload, actor_id: order }), encode(key, { ...payload, contract_version: null }),
    encode(key, { ...payload, verification_status: "green" }),
    encode(key, { ...payload, order_number: "SO-2026-0002" }),
  ]) assert.equal((await handle(request(ingestPath, body))).status, 400);
  assert.equal(calls.commits, 0);
});
test("bounded body and malformed UTF-8 fail before any authority call", async () => {
  const { handle, calls } = fixture();
  assert.equal((await handle(request(ingestPath, "x".repeat(65537)))).status, 413);
  assert.equal((await handle(request(ingestPath, Buffer.from([0xff])))).status, 400);
  assert.equal(calls.commits, 0);
});
test("unknown readback and authority denied never produce signed success", async () => {
  const { handle, authority, calls } = fixture();
  assert.equal((await handle(request(readPath, read))).status, 404);
  authority.commit = async () => ({ kind: "denied" });
  const denied = await handle(request(ingestPath, raw));
  assert.equal(denied.status, 403);
  assert.equal(denied.headers.has("x-central-signature"), false);
  assert.equal(calls.effects, 0);
});
test("authority failure, malformed receipt, and incorrect digest fail closed", async () => {
  const { handle, authority } = fixture();
  for (const receipt of [
    null, { idempotency_key: key, central_reference: "mock", submitted_at: "2026-12-12T00:00:00Z", ingest_sha256: digest(raw) },
    { idempotency_key: key, central_reference: reference, submitted_at: "2026-02-30T00:00:00Z", ingest_sha256: digest(raw) },
    { idempotency_key: key, central_reference: reference, submitted_at: "2026-12-12T00:00:00Z", ingest_sha256: "a".repeat(64) },
  ]) {
    authority.commit = async () => ({ kind: "committed", receipt });
    const failure = await handle(request(ingestPath, raw));
    assert.equal(failure.status, 503);
    assert.equal(failure.headers.has("x-central-signature"), false);
  }
  authority.commit = async () => { throw Error("unavailable"); };
  assert.equal((await handle(request(ingestPath, raw))).status, 503);
});
test("method, origin and unknown path denied; missing adapter cannot instantiate", async () => {
  const { handle, authority, calls } = fixture();
  assert.equal((await handle(request(ingestPath, "", undefined, "GET"))).status, 405);
  assert.equal((await handle(request("/other", raw))).status, 404);
  assert.equal((await handle(new Request("https://other.invalid/wa18/ingest", { method: "POST" }))).status, 404);
  assert.throws(() => createWa18Provider({ origin, secret }), /CONFIGURATION_REQUIRED/);
  assert.throws(() => createWa18Provider({ origin: "http://offline.invalid", secret, authority }), /CONFIGURATION_REQUIRED/);
  assert.deepEqual(calls, { commits: 0, reads: 0, effects: 0 });
});

test("RPC authority forwards original raw bytes and uses independent readback RPC", async () => {
  const calls = [];
  const { authority: fixtureAuthority } = fixture();
  const authority = createWa18RpcAuthority({ async rpc(name, args) {
    calls.push({ name, args });
    if (name === "wa18_provider_commit_candidate") {
      return { data: await fixtureAuthority.commit({ key: args.p_key, ingestDigest: args.p_ingest_sha256 }) };
    }
    if (name === "wa18_provider_readback_candidate") return { data: await fixtureAuthority.readback(args.p_key) };
    throw new Error("unexpected RPC");
  } });
  const handle = createWa18Provider({ origin, secret, authority });
  const first = await verify(await handle(request(ingestPath, raw)));
  assert.deepEqual(await verify(await handle(request(readPath, read))), first);
  assert.deepEqual(calls, [
    { name: "wa18_provider_commit_candidate", args: { p_key: key, p_payload: payload, p_ingest_sha256: digest(raw), p_raw: raw } },
    { name: "wa18_provider_readback_candidate", args: { p_key: key } },
  ]);
});
test("RPC conflicts, authorization and unavailable database errors fail closed", async () => {
  for (const [code, status] of [["23505",409],["42501",403],["55000",403],["XX000",503],["40001",503],["40P01",503]]) {
    const authority = createWa18RpcAuthority({ async rpc() { return { error: { code } }; } });
    const response = await createWa18Provider({ origin, secret, authority })(request(ingestPath, raw));
    assert.equal(response.status, status);
    assert.equal(response.headers.has("x-central-signature"), false);
  }
});

test("shared SQL wire vector has exact fixed digest", () => {
  const wire = "{\"idempotency_key\":\"barcode_app|dispatch_gate|CTN-SO-2099-999901|a8200000-0000-4000-8000-000000000001\",\"payload\":{\"barcode_value\":\"CTN-SO-2099-999901\",\"contract_version\":\"1.0\",\"entity_type\":\"order\",\"expected_barcode\":\"CTN-SO-2099-999901\",\"order_id\":\"a8200000-0000-4000-8000-000000000001\",\"order_number\":\"SO-2099-999901\",\"scan_source\":\"barcode_app_gate_scan\",\"scan_type\":\"dispatch_gate\",\"source_app\":\"barcode_app\",\"verification_status\":\"verified\",\"verification_type\":\"gate_check\"}}";
  const parsed = JSON.parse(wire);
  assert.equal(encode(parsed.idempotency_key, parsed.payload), wire);
  assert.equal(digest(wire), "62a43574194f8b478227e5d921a83c517cfc58c5a196b15c9856395e4049bd27");
});
