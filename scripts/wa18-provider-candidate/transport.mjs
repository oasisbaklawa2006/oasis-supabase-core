// Offline Step 19.7 candidate only. No listener, database client, or deployment wiring.
import { createHash, createHmac, timingSafeEqual } from "node:crypto";

const MAX_BODY = 64 * 1024;
const UUID = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$(?![\s\S])/;
const DIGEST = /^[a-f0-9]{64}$(?![\s\S])/;
const ORDER = /^SO-[0-9]{4}-[0-9]{4,6}$(?![\s\S])/;
const FIELDS = [
  "source_app", "scan_type", "verification_type", "entity_type", "order_id",
  "order_number", "barcode_value", "expected_barcode", "verification_status", "scan_source",
];
const isObject = value => value !== null && typeof value === "object" && !Array.isArray(value);
const json = (status, error) => new Response(JSON.stringify({ error }), {
  status, headers: { "content-type": "application/json", "cache-control": "no-store" },
});
const mac = (secret, bytes) => createHmac("sha256", secret).update(bytes).digest();
const sha256 = bytes => createHash("sha256").update(bytes).digest("hex");

function isKey(key) {
  if (typeof key !== "string" || key.length > 512) return false;
  const parts = key.split("|");
  return parts.length === 4 && parts[0] === "barcode_app" &&
    ["dispatch_gate", "carton"].includes(parts[1]) &&
    parts[2].startsWith("CTN-") && ORDER.test(parts[2].slice(4)) && UUID.test(parts[3]);
}

function validPayload(key, payload) {
  if (!isObject(payload) || !isKey(key)) return false;
  const fields = Object.keys(payload);
  if (fields.some(field => !FIELDS.includes(field) && field !== "contract_version") ||
      FIELDS.some(field => typeof payload[field] !== "string") ||
      (Object.hasOwn(payload, "contract_version") && payload.contract_version !== "1.0")) return false;
  const type = payload.scan_type;
  const gate = type === "dispatch_gate";
  return payload.source_app === "barcode_app" && payload.entity_type === "order" &&
    payload.verification_status === "verified" && (gate || type === "carton") &&
    UUID.test(payload.order_id) && ORDER.test(payload.order_number) &&
    payload.barcode_value === "CTN-" + payload.order_number &&
    payload.expected_barcode === payload.barcode_value &&
    payload.verification_type === (gate ? "gate_check" : "identity_match") &&
    payload.scan_source === (gate ? "barcode_app_gate_scan" : "barcode_app_carton_scan") &&
    key === ["barcode_app", type, payload.barcode_value, payload.order_id].join("|");
}

function canonicalIngest(key, payload) {
  return JSON.stringify({ idempotency_key: key, payload }, (_name, value) => {
    if (!isObject(value)) return value;
    return Object.fromEntries(Object.keys(value).sort().map(field => [field, value[field]]));
  });
}

async function boundedBody(request) {
  const reader = request.body?.getReader();
  if (!reader) return Buffer.alloc(0);
  const chunks = [];
  let total = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (total > MAX_BODY) {
        // Do not await cancellation: a stalled cancel must not block the 413 response.
        reader.cancel().catch(() => undefined);
        return null;
      }
      chunks.push(Buffer.from(value));
    }
    return Buffer.concat(chunks, total);
  } finally {
    reader.releaseLock();
  }
}

function validTimestamp(value) {
  if (typeof value !== "string" || !value.endsWith("Z") || !/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?Z$/.test(value)) return false;
  const milliseconds = Date.parse(value);
  return Number.isFinite(milliseconds) && new Date(milliseconds).toISOString().slice(0, 19) === value.slice(0, 19);
}

function signedReceipt(secret, result, key, ingestDigest) {
  const receipt = result?.receipt;
  if (result?.kind !== "committed" || !isObject(receipt) ||
      receipt.idempotency_key !== key || typeof receipt.central_reference !== "string" ||
      !UUID.test(receipt.central_reference) || !validTimestamp(receipt.submitted_at) ||
      typeof receipt.ingest_sha256 !== "string" || !DIGEST.test(receipt.ingest_sha256) ||
      (ingestDigest !== undefined && receipt.ingest_sha256 !== ingestDigest)) {
    return json(503, "authoritative_receipt_unavailable");
  }
  // Only fields read from committed evidence are signed. Never derive a receipt
  // from a pending Core claim, a request timestamp, or an in-memory fallback.
  const body = JSON.stringify({
    status: "submitted", idempotency_key: key,
    central_reference: receipt.central_reference, submitted_at: receipt.submitted_at,
    ingest_sha256: receipt.ingest_sha256,
  });
  return new Response(body, { status: 200, headers: {
    "content-type": "application/json", "cache-control": "no-store",
    "x-central-signature": mac(secret, body).toString("hex"),
  } });
}

// Authority adapter contract:
// commit({key,payload,ingestDigest,rawBody}) must atomically revalidate the canonical
// claim, session, actor, history and order, write actual operational evidence,
// persist the exact ingest digest, and return the committed durable receipt.
// readback(key) must independently query that evidence and digest; no mutation.
// Expected outcome kinds: committed, conflict, denied, missing, unavailable.
// No adapter implementation or live runtime is supplied by this offline tranche.
export function createWa18Provider({ origin, secret, authority }) {
  const target = new URL(origin);
  if (target.protocol !== "https:" || target.origin !== origin ||
      typeof secret !== "string" || Buffer.byteLength(secret) < 32 ||
      typeof authority?.commit !== "function" || typeof authority?.readback !== "function") {
    throw new Error("WA18_PROVIDER_CONFIGURATION_REQUIRED");
  }
  return async function handle(request) {
    const url = new URL(request.url);
    if (url.origin !== origin || url.username || url.password || url.search || url.hash) {
      return json(404, "not_found");
    }
    const ingest = url.pathname === "/wa18/ingest";
    if (!ingest && url.pathname !== "/wa18/readback") return json(404, "not_found");
    if (request.method !== "POST") return json(405, "method_not_allowed");
    if (request.headers.get("content-type")?.split(";")[0].trim().toLowerCase() !== "application/json") {
      return json(415, "unsupported_media_type");
    }
    const signature = request.headers.get("x-oasis-signature") || "";
    if (!DIGEST.test(signature)) return json(401, "invalid_signature");
    let raw;
    try { raw = await boundedBody(request); } catch { return json(400, "invalid_body"); }
    if (raw === null) return json(413, "body_too_large");
    const signed = ingest ? raw : Buffer.concat([Buffer.from("POST\n" + url.pathname + "\n"), raw]);
    if (!timingSafeEqual(mac(secret, signed), Buffer.from(signature, "hex"))) {
      return json(401, "invalid_signature");
    }
    let parsed, decoded;
    try {
      decoded = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(raw);
      parsed = JSON.parse(decoded);
    } catch { return json(400, "invalid_body"); }
    if (!isObject(parsed) || !isKey(parsed.idempotency_key)) return json(400, "invalid_envelope");
    const key = parsed.idempotency_key;
    let digest;
    try {
      let result;
      if (ingest) {
        if (!validPayload(key, parsed.payload) || decoded !== canonicalIngest(key, parsed.payload)) {
          return json(400, "invalid_envelope");
        }
        digest = sha256(raw);
        result = await authority.commit({ key, payload: parsed.payload, ingestDigest: digest, rawBody: decoded });
      } else {
        if (decoded !== JSON.stringify({ action: "readback", idempotency_key: key })) {
          return json(400, "invalid_envelope");
        }
        result = await authority.readback(key);
      }
      if (result?.kind === "conflict") return json(409, "idempotency_conflict");
      if (result?.kind === "denied") return json(403, "authority_denied");
      if (result?.kind === "missing") return json(404, "receipt_not_found");
      return signedReceipt(secret, result, key, digest);
    } catch { return json(503, "authoritative_receipt_unavailable"); }
  };
}
