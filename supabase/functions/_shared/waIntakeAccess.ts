/**
 * Gate for the WhatsApp intake helper functions: an internal service-role call,
 * or an internal-staff JWT whose user holds wa.intake.read in Core RBAC.
 */
import { createClient } from "npm:@supabase/supabase-js@2.45.0";
import { requireInternalStaff } from "./requireInternalStaff.ts";

const DEFAULT_ORIGINS = [
  "https://b2b.oasisbaklawa.com",
  "https://cursor-central-vercel.vercel.app",
];

/** Echoes an allowlisted Origin only; never "*". WA_ALLOWED_ORIGINS replaces the default list. */
export function waCorsHeaders(req: Request): Record<string, string> {
  const configured = (Deno.env.get("WA_ALLOWED_ORIGINS") ?? "")
    .split(",").map((value) => value.trim()).filter(Boolean);
  const allowed = configured.length ? configured : DEFAULT_ORIGINS;
  const origin = req.headers.get("Origin") ?? "";
  return {
    ...(allowed.includes(origin)
      ? { "Access-Control-Allow-Origin": origin }
      : {}),
    "Access-Control-Allow-Headers":
      "authorization, x-client-info, apikey, content-type, x-supabase-client-platform, x-supabase-client-platform-version, x-supabase-client-runtime, x-supabase-client-runtime-version",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    Vary: "Origin",
  };
}

export type WaIntakeAccess =
  | { ok: true }
  | { ok: false; status: 401 | 403 | 500; error: string };

export async function requireWaIntakeRead(
  req: Request,
): Promise<WaIntakeAccess> {
  const authorization = await requireInternalStaff(req);
  if (!authorization.ok) return authorization;
  if (authorization.caller.kind === "service_role") return { ok: true };

  // has_whatsapp_permission evaluates auth.uid(), so it runs under the caller's JWT.
  const url = Deno.env.get("SUPABASE_URL") ?? "";
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY") ??
    Deno.env.get("SUPABASE_PUBLISHABLE_KEY") ?? "";
  if (!url || !anonKey) {
    console.error("[waIntakeAccess] project URL or anon key is not configured");
    return { ok: false, status: 500, error: "Unable to verify permission" };
  }
  const callerAuthorization = req.headers.get("Authorization");
  if (!callerAuthorization) return { ok: false, status: 401, error: "Unauthorized" };

  const userClient = createClient(url, anonKey, {
    auth: { persistSession: false, autoRefreshToken: false },
    global: { headers: { Authorization: callerAuthorization } },
  });
  const { data, error } = await userClient.rpc("has_whatsapp_permission", {
    p_permission_key: "wa.intake.read",
  });
  if (error) {
    console.error("[waIntakeAccess] permission lookup failed:", error.message);
    return { ok: false, status: 500, error: "Unable to verify permission" };
  }
  return data === true
    ? { ok: true }
    : { ok: false, status: 403, error: "Forbidden" };
}
