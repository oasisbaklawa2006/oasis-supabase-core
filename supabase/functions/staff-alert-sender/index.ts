/** @file Scheduler-facing sender for queued staff WhatsApp alerts. Off unless STAFF_ALERTS_ENABLED=true. */
import {
  createClient,
  type SupabaseClient,
} from "npm:@supabase/supabase-js@2.95.0";
import { selectClick2ApiProviderMessageId } from "../_shared/whatsappProviderAcceptance.ts";

const ENDPOINT = "https://crm.click2api.in/api/v1/messages";
// Five sends of at most 20s each stay inside the two-minute claim lease.
const BATCH = 5;
const TEMPLATE_LANGUAGE = "en";
const TEMPLATE_NAMES = {
  new_message: "staff_new_message",
  unclaimed: "staff_unclaimed_message",
  new_order: "staff_new_order",
} as const;
const JSON_HEADERS = {
  "Content-Type": "application/json",
  "Cache-Control": "no-store",
  "X-Content-Type-Options": "nosniff",
};

export type StaffAlert = {
  alert_id: string;
  lease_token: string;
  kind: "new_message" | "unclaimed" | "new_order";
  phone_e164: string;
  customer_label: string;
  message_at: string;
};

type Outcome = "sent" | "retry" | "failed" | "unknown";
type SendResult = {
  outcome: Outcome;
  messageId?: string;
  error?: string;
  stop?: boolean;
};

const respond = (body: Record<string, unknown>, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: JSON_HEADERS });

/** WhatsApp refuses parameters with line breaks, tabs or long runs of spaces. */
function parameter(value: string): string {
  return value.replace(/[\s\p{Cc}]+/gu, " ").trim().slice(0, 120) ||
    "a customer";
}

export function alertPayload(alert: StaffAlert, now: Date) {
  const at = new Date(alert.message_at);
  const second = alert.kind === "unclaimed"
    ? String(Math.max(1, Math.round((now.getTime() - at.getTime()) / 60_000)))
    : new Intl.DateTimeFormat("en-IN", {
      timeZone: "Asia/Kolkata",
      day: "numeric",
      month: "short",
      hour: "numeric",
      minute: "2-digit",
      hour12: true,
    }).format(at);
  return {
    messaging_product: "whatsapp",
    to: alert.phone_e164.replace(/^\+/, ""),
    type: "template",
    template: {
      name: TEMPLATE_NAMES[alert.kind],
      language: { code: TEMPLATE_LANGUAGE },
      components: [{
        type: "body",
        parameters: [alert.customer_label, second].map((text) => ({
          type: "text",
          text: parameter(text),
        })),
      }],
    },
  };
}

/** A send that may have reached the phone is "unknown" and is never repeated. */
export async function sendAlert(
  alert: StaffAlert,
  apiKey: string,
  accessToken: string,
  fetcher: typeof fetch = fetch,
): Promise<SendResult> {
  let response: Response;
  try {
    response = await fetcher(ENDPOINT, {
      method: "POST",
      redirect: "manual",
      signal: AbortSignal.timeout(20_000),
      headers: {
        "Content-Type": "application/json",
        apikey: apiKey,
        ...(accessToken ? { Authorization: `Bearer ${accessToken}` } : {}),
      },
      body: JSON.stringify(alertPayload(alert, new Date())),
    });
  } catch {
    return { outcome: "unknown", error: "NETWORK", stop: true };
  }
  const error = `HTTP_${response.status}`;
  if (response.ok) {
    const id = selectClick2ApiProviderMessageId(
      await response.json().catch(() => null),
    );
    return id == null
      ? { outcome: "unknown", error: `${error}_NO_PROVIDER_ID` }
      : { outcome: "sent", messageId: String(id) };
  }
  await response.body?.cancel();
  // Refused before acceptance: safe to try again later.
  if (response.status === 401 || response.status === 429) {
    return { outcome: "retry", error, stop: true };
  }
  if (response.status >= 400 && response.status < 500) {
    return { outcome: "failed", error };
  }
  return { outcome: "unknown", error, stop: true };
}

export async function handleStaffAlertRequest(
  req: Request,
  admin: SupabaseClient,
  env: (name: string) => string | undefined,
  fetcher: typeof fetch = fetch,
): Promise<Response> {
  if (req.method !== "POST") {
    return respond({ success: false, error: "METHOD_NOT_ALLOWED" }, 405);
  }
  const candidate = req.headers.get("x-oasis-worker-secret")?.trim() ?? "";
  if (!candidate) {
    return respond({ success: false, error: "unauthorized" }, 401);
  }
  // Same Vault-held machine secret as the other WhatsApp outbox sender.
  const authority = await admin.rpc(
    "verify_whatsapp_operator_reply_consumer_secret",
    { _candidate: candidate },
  );
  if (authority.error) {
    return respond({ success: false, error: "authority_unavailable" }, 500);
  }
  if (authority.data !== true) {
    return respond({ success: false, error: "forbidden" }, 403);
  }

  if (env("STAFF_ALERTS_ENABLED") !== "true") {
    return respond({ success: true, enabled: false, claimed: 0 });
  }
  const apiKey = env("CLICK2API_API_KEY")?.trim();
  if (!apiKey) {
    return respond({ success: false, error: "PROVIDER_NOT_CONFIGURED" }, 503);
  }

  const escalation = await admin.rpc("enqueue_unclaimed_staff_alerts_v1");
  const claim = await admin.rpc("claim_staff_alerts_v1", { p_limit: BATCH });
  if (claim.error) {
    return respond({ success: false, error: "CLAIM_FAILED" }, 502);
  }
  const alerts = (claim.data ?? []) as StaffAlert[];
  const counts: Record<Outcome, number> = {
    sent: 0,
    retry: 0,
    failed: 0,
    unknown: 0,
  };
  let unrecorded = 0;
  let stopped = false;
  for (const alert of alerts) {
    // Claimed but unsent after a stop: hand back for a later tick.
    const result: SendResult = stopped
      ? { outcome: "retry", error: "BATCH_STOPPED" }
      : await sendAlert(
        alert,
        apiKey,
        env("CLICK2API_ACCESS_TOKEN")?.trim() ?? "",
        fetcher,
      );
    stopped ||= result.stop === true;
    counts[result.outcome] += 1;
    const done = await admin.rpc("complete_staff_alert_v1", {
      p_alert_id: alert.alert_id,
      p_lease_token: alert.lease_token,
      p_outcome: result.outcome,
      p_provider_message_id: result.messageId ?? null,
      p_error_code: result.error ?? null,
    });
    if (done.error || done.data !== true) {
      unrecorded += 1;
      // The database cannot record outcomes: send nothing more.
      stopped = true;
    }
  }
  const success = !escalation.error && unrecorded === 0 &&
    counts.failed === 0 && counts.unknown === 0 && !stopped;
  return respond({
    success,
    enabled: true,
    claimed: alerts.length,
    unrecorded,
    escalation_failed: Boolean(escalation.error),
    ...counts,
  }, success ? 200 : 502);
}

if (import.meta.main) {
  Deno.serve(async (req) => {
    const url = Deno.env.get("SUPABASE_URL");
    const key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
    if (!url || !key) {
      return respond({ success: false, error: "NOT_CONFIGURED" }, 503);
    }
    try {
      const admin = createClient(url, key, {
        auth: { persistSession: false, autoRefreshToken: false },
      });
      return await handleStaffAlertRequest(
        req,
        admin,
        (name) => Deno.env.get(name),
      );
    } catch {
      console.error("[staff-alert-sender] unexpected failure");
      return respond({ success: false, error: "SENDER_FAILED" }, 502);
    }
  });
}
