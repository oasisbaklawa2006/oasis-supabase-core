// Candidate RPC adapter. No client construction, credentials, endpoint or listener.
// Only a separately authorized server-side client may be injected.
const unavailable = () => ({ kind: "unavailable" });
function outcome(result) {
  if (!result || result.error) {
    switch (result?.error?.code) {
      case "23505": return { kind: "conflict" };
      case "42501":
      case "55000": return { kind: "denied" };
      default: return unavailable();
    }
  }
  const value = result.data;
  return value && ["committed", "missing", "denied", "conflict"].includes(value.kind)
    ? value : unavailable();
}
export function createWa18RpcAuthority(client) {
  if (typeof client?.rpc !== "function") throw new Error("WA18_AUTHORITY_CLIENT_REQUIRED");
  return {
    async commit({ key, payload, ingestDigest, rawBody }) {
      if (typeof rawBody !== "string" || typeof ingestDigest !== "string") return unavailable();
      try {
        return outcome(await client.rpc("wa18_provider_commit_candidate", {
          p_key: key, p_payload: payload, p_ingest_sha256: ingestDigest, p_raw: rawBody,
        }));
      } catch { return unavailable(); }
    },
    async readback(key) {
      try {
        return outcome(await client.rpc("wa18_provider_readback_candidate", { p_key: key }));
      } catch { return unavailable(); }
    },
  };
}
