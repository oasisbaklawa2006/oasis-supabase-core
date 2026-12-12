/** Server-only signed Central transport. No request-derived destination URLs. */
import { instantMicros, isCanonicalReceipt } from "./proof.ts";

type Obj = Record<string, unknown>;

async function hmac(secret: string, input: string): Promise<Uint8Array> {
  const key = await crypto.subtle.importKey(
    "raw", new TextEncoder().encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"],
  );
  return new Uint8Array(await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(input)));
}
function hex(a: Uint8Array): string {
  return Array.from(a, v => v.toString(16).padStart(2, "0")).join("");
}
function unhex(s: string): Uint8Array | null {
  if (!/^[a-f0-9]{64}$/i.test(s)) return null;
  const pairs = s.match(/../g);
  return pairs ? Uint8Array.from(pairs, v => parseInt(v, 16)) : null;
}
async function verifyHmac(secret: string, raw: ArrayBuffer, signature: Uint8Array): Promise<boolean> {
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" }, false, ["verify"]);
  return crypto.subtle.verify("HMAC", key, new Uint8Array(signature), raw);
}

// Only administrator-configured, explicitly allowed HTTPS origins may receive signed requests.
function centralTarget(operation: "ingest" | "readback"): URL {
  const configured = operation === "ingest"
    ? Deno.env.get("CENTRAL_SCAN_INGEST_URL")
    : Deno.env.get("CENTRAL_SCAN_READBACK_URL");
  if (!configured) throw new Error("CENTRAL_ENDPOINT_NOT_CONFIGURED");
  const target = new URL(configured);
  const allowed = Deno.env.get("CENTRAL_SCAN_ALLOWED_ORIGIN");
  if (!allowed || target.protocol !== "https:" || target.origin !== allowed ||
      target.username || target.password || target.hash || target.search) {
    throw new Error("CENTRAL_ENDPOINT_NOT_ALLOWED");
  }
  return target;
}
class ResponseBodyUnavailable extends Error {}

// Bound provider response memory before verifying the exact received bytes.
// A transport interruption is different from a fully received invalid proof.
async function readProviderBody(response: Response): Promise<ArrayBuffer> {
  const reader = response.body?.getReader();
  if (!reader) return new ArrayBuffer(0);
  const buffer = new Uint8Array(64 * 1024);
  let length = 0;
  try {
    for (let finished = false; !finished;) {
      const chunk = await reader.read().catch(() => {
        throw new ResponseBodyUnavailable("CENTRAL_RESPONSE_BODY_UNAVAILABLE");
      });
      finished = chunk.done;
      if (chunk.done) break;
      if (chunk.value.byteLength > buffer.byteLength - length) {
        await reader.cancel().catch(() => undefined);
        throw new Error("CENTRAL_RESPONSE_TOO_LARGE");
      }
      buffer.set(chunk.value, length);
      length += chunk.value.byteLength;
    }
  } finally {
    reader.releaseLock();
  }
  return buffer.buffer.slice(0, length);
}

async function verifiedCentralResponse(response: Response, secret: string): Promise<Obj> {
  if (!response.ok) throw new Error("CENTRAL_SIGNED_RESPONSE_UNAVAILABLE");
  const raw = await readProviderBody(response);
  const sig = unhex(response.headers.get("x-central-signature") || "");
  if (!sig || !(await verifyHmac(secret, raw, sig))) {
    throw new Error("CENTRAL_SIGNED_RESPONSE_UNAVAILABLE");
  }
  const value: unknown = JSON.parse(new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(raw));
  if (value === null || Array.isArray(value) || typeof value !== "object") {
    throw new Error("CENTRAL_INVALID_RESPONSE");
  }
  return value as Obj;
}
function assertCentralProof(value: Obj, key: string, ref?: string, submittedAt?: string): void {
  if (value.status !== "submitted" || value.idempotency_key !== key ||
      !isCanonicalReceipt(value.central_reference) || instantMicros(value.submitted_at) === null ||
      (ref !== undefined && value.central_reference !== ref) ||
      (submittedAt !== undefined && instantMicros(value.submitted_at) !== instantMicros(submittedAt))) {
    throw new Error("CENTRAL_READBACK_MISMATCH");
  }
}
export async function centralReadback(
  secret: string, key: string,
): Promise<Obj> {
  const target = centralTarget("readback");
  // Keep request-derived data entirely outside the HTTP destination.
  // The readback operation is read-only despite using POST for its envelope.
  const raw = JSON.stringify({ action: "readback", idempotency_key: key });
  const methodPath = "POST\n" + target.pathname + "\n" + raw;
  const res = await fetch(target, {
    redirect: "error",
    method: "POST",
    body: raw,
    headers: {
      "x-oasis-signature": hex(await hmac(secret, methodPath)),
      "Accept": "application/json",
      "Content-Type": "application/json",
    },
    signal: AbortSignal.timeout(10000),
  });
  if (!res.ok) {
    await res.body?.cancel().catch(() => undefined);
    throw new Error("CENTRAL_READBACK_REJECTED");
  }
  const signed = await verifiedCentralResponse(res, secret);
  assertCentralProof(signed, key);
  return signed;
}
export class UncertainIngest extends Error {}

export async function centralIngest(
  secret: string, key: string, raw: string,
): Promise<Obj> {
  const target = centralTarget("ingest");
  const signature = hex(await hmac(secret, raw));
  let res: Response;
  try {
    res = await fetch(target, {
      redirect: "error",
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "x-oasis-signature": signature,
      },
      body: raw,
      signal: AbortSignal.timeout(10000),
    });
  } catch { throw new UncertainIngest("CENTRAL_INGEST_OUTCOME_UNKNOWN"); }
  if (!res.ok) {
    await res.body?.cancel().catch(() => undefined);
    if (res.status === 409 || res.status >= 500 || res.status === 408) {
      throw new UncertainIngest("CENTRAL_INGEST_OUTCOME_UNKNOWN");
    }
    throw new Error("CENTRAL_INGEST_REJECTED");
  }
  try {
    const signed = await verifiedCentralResponse(res, secret);
    assertCentralProof(signed, key);
    return signed;
  } catch (error) {
    if (error instanceof ResponseBodyUnavailable) {
      throw new UncertainIngest("CENTRAL_INGEST_OUTCOME_UNKNOWN");
    }
    throw error;
  }
}

export function assertMatchingReceipt(actual: Obj, expected: Obj, key: string): void {
  assertCentralProof(expected, key);
  assertCentralProof(actual, key, expected.central_reference as string, expected.submitted_at as string);
}

// The fallback is safe only if Central proves the exact original ingest body was committed.
// A key alone cannot distinguish a conflicting payload with that same identity.
export async function recoverUncertainIngest(secret: string, key: string, raw: string): Promise<Obj> {
  const proof = await centralReadback(secret, key);
  const digest = hex(new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(raw))));
  if (proof.ingest_sha256 !== digest) throw new Error("CENTRAL_INGEST_BINDING_MISMATCH");
  return proof;
}

