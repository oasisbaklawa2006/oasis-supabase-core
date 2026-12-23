/** Fail-closed access to the Edge Runtime's project configuration. */
export function projectServiceConfig(): { url: string; serviceKey: string } | null {
  const url = Deno.env.get("SUPABASE_URL") ?? "";
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  return url && serviceKey ? { url, serviceKey } : null;
}

const PROJECT_HOST_SUFFIX = ".supabase.co";
const CUSTOM_PROJECT_HOSTS = new Set(["api.oasisbaklawa.com"]);
const LOCAL_STACK_HOSTS = new Set(["kong", "localhost", "127.0.0.1", "host.docker.internal"]);

/**
 * URL of a function in this project. Throws for any other host, because callers
 * attach the service-role key to the request.
 */
export function projectFunctionUrl(baseUrl: string, functionName: string): string {
  const target = new URL(`/functions/v1/${encodeURIComponent(functionName)}`, baseUrl);
  const hosted = target.protocol === "https:" &&
    (target.hostname.endsWith(PROJECT_HOST_SUFFIX) || CUSTOM_PROJECT_HOSTS.has(target.hostname));
  const local = target.protocol === "http:" && LOCAL_STACK_HOSTS.has(target.hostname);
  if (!hosted && !local) throw new Error("UNTRUSTED_PROJECT_URL");
  return target.toString();
}
