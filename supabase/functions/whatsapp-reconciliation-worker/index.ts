/** @file Service-role WhatsApp system reconciliation worker for governed inbox auditing. */
import { createClient } from "npm:@supabase/supabase-js@2.95.0";

const headers = { "Content-Type": "application/json" };
const respond = (body: Record<string, unknown>, status = 200) =>
  new Response(JSON.stringify(body), { status, headers });

/** Builds a compact hour key for reconciliation idempotency keys. */
const hourKey = (date: Date): string =>
  date.toISOString().slice(0, 13).replace(/[-T:]/g, "");

/** Parses an optional reconciliation window from the request body. skipcq: JS-0067 */
function parseWindowMinutes(body: Record<string, unknown>): number | Response {
  if (body.window_minutes === undefined) return 60;
  const parsed = Number(body.window_minutes);
  if (!Number.isInteger(parsed) || parsed < 5 || parsed > 1440) {
    return respond({ success: false, error: "WINDOW_MINUTES_OUT_OF_RANGE" }, 400);
  }
  return parsed;
}

/** Runs governed system reconciliation for the requested rolling window. skipcq: JS-0067, JS-R1005 */
async function handleReconciliation(req: Request): Promise<Response> {
  if (req.method !== "POST") {
    return respond({ success: false, error: "METHOD_NOT_ALLOWED" }, 405);
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? "";
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  const authorization = req.headers.get("Authorization") ?? "";
  if (!supabaseUrl || !serviceRoleKey) {
    return respond({ success: false, error: "WORKER_NOT_CONFIGURED" }, 503);
  }
  if (authorization !== `Bearer ${serviceRoleKey}`) {
    return respond({ success: false, error: "TRUSTED_PROCESSOR_REQUIRED" }, 401);
  }

  const body = await req.json().catch(() => ({})) as Record<string, unknown>;
  const windowMinutes = parseWindowMinutes(body);
  if (windowMinutes instanceof Response) return windowMinutes;

  const end = new Date();
  const start = new Date(end.getTime() - windowMinutes * 60_000);
  const due = new Date(end.getTime() + 4 * 60 * 60_000);
  const key = `hour-${hourKey(end)}-window-${windowMinutes}`;
  const admin = createClient(supabaseUrl, serviceRoleKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  const { data, error } = await admin.rpc("whatsapp_run_system_reconciliation", {
    p_window_start: start.toISOString(),
    p_window_end: end.toISOString(),
    p_shift_code: "SYSTEM_ROLLING",
    p_exception_due_at: due.toISOString(),
    p_idempotency_key: key,
  });
  if (error) {
    console.error(
      "[whatsapp-reconciliation-worker] reconciliation failed",
      error.code ?? "RPC_ERROR",
    );
    return respond({ success: false, error: "RECONCILIATION_FAILED" }, 502);
  }

  return respond({ success: true, reconciliation: data, human_signoff_required: true });
}

Deno.serve((req) =>
  handleReconciliation(req).catch((error) => {
    const code = error instanceof Error ? error.message : "RECONCILIATION_WORKER_FAILED";
    console.error("[whatsapp-reconciliation-worker]", code.slice(0, 240));
    return respond({ success: false, error: code.slice(0, 240) }, 502);
  }),
);

// cert-only marker for an isolated preview replay check; not for merge.
