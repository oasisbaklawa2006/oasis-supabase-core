// QA-only service wiring; no environment access at import time and no live calls until a signed request.
import { createWa18Provider } from "../../scripts/wa18-provider-candidate/transport.mjs";
import { createWa18RpcAuthority } from "../../scripts/wa18-provider-candidate/rpc-authority.mjs";

export const QA_REF = "skhpmltfjgqitntkmclb";
const QA_URL = "https://" + QA_REF + ".supabase.co";
const allowedRpc = new Set(["wa18_provider_commit_v1", "wa18_provider_readback_v1"]);
const MAX_RPC_BYTES = 65536;
const fail = () => new Error("WA18_QA_CONFIGURATION_INVALID");

export function readConfig(env) {
  if (env.WA18_PROVIDER_MODE !== "qa" || env.WA18_PROVIDER_ENABLED !== "true" ||
      env.WA18_QA_SUPABASE_URL !== QA_URL) throw fail();
  const origin = env.CENTRAL_SCAN_ALLOWED_ORIGIN;
  let parsed;
  try { parsed = new URL(origin); } catch { throw fail(); }
  if (parsed.protocol !== "https:" || parsed.origin !== origin ||
      parsed.hostname === "localhost" || parsed.hostname.endsWith(".supabase.co") ||
      !/^[a-z0-9.-]+$/.test(parsed.hostname) || !parsed.hostname.includes(".") ||
      parsed.hostname.includes("tcxvcatsqqertcnycuop") ||
      env.CENTRAL_SCAN_INGEST_URL !== origin + "/wa18/ingest" ||
      env.CENTRAL_SCAN_READBACK_URL !== origin + "/wa18/readback") throw fail();
  const secret = env.CENTRAL_SCAN_SHARED_SECRET;
  const key = env.WA18_QA_SERVICE_ROLE_JWT;
  if (typeof secret !== "string" || Buffer.byteLength(secret) < 32 || secret.trim() !== secret ||
      typeof key !== "string" || key === secret || !/^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/.test(key)) throw fail();
  // This is an additional local mismatch guard, NOT signature verification.
  // The exact pinned QA PostgREST endpoint validates the credential itself.
  try {
    const claims = JSON.parse(Buffer.from(key.split(".")[1], "base64url").toString("utf8"));
    if (claims.ref !== QA_REF || claims.role !== "service_role" ||
        (claims.exp !== undefined && (!Number.isFinite(claims.exp) || claims.exp <= Date.now()/1000))) throw fail();
  } catch { throw fail(); }
  const port = Number(env.PORT ?? "8080");
  if (!Number.isInteger(port) || port < 1024 || port > 65535) throw fail();
  return { origin, secret, key, port };
}

async function readJson(response) {
  const reader = response.body?.getReader();
  if (!reader) throw Error("RPC_RESPONSE_INVALID");
  const chunks = [];
  let total = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (total > MAX_RPC_BYTES) {
        reader.cancel().catch(() => undefined);
        throw Error("RPC_RESPONSE_INVALID");
      }
      chunks.push(Buffer.from(value));
    }
    return JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(Buffer.concat(chunks)));
  } finally { reader.releaseLock(); }
}

export function createQaRpcClient(config, fetchImpl = fetch) {
  return { async rpc(name, args) {
    if (!allowedRpc.has(name)) throw Error("WA18_RPC_NOT_ALLOWED");
    const response = await fetchImpl(QA_URL + "/rest/v1/rpc/" + name, {
      method: "POST", redirect: "error", cache: "no-store",
      signal: AbortSignal.timeout(10000),
      headers: { apikey: config.key, authorization: "Bearer " + config.key,
        "content-type": "application/json", accept: "application/json" },
      body: JSON.stringify(args),
    });
    const data = await readJson(response);
    if (!response.ok) {
      // Map only expected authoritative SQLSTATEs. Never expose DB errors.
      const code = typeof data?.code === "string" && /^[0-9A-Z]{5}$/.test(data.code) ? data.code : null;
      return { data: null, error: { code } };
    }
    return { data, error: null };
  } };
}

export function createQaHandler(config, fetchImpl = fetch) {
  return createWa18Provider({
    origin: config.origin, secret: config.secret,
    authority: createWa18RpcAuthority(createQaRpcClient(config, fetchImpl)),
  });
}
