import type { SupabaseClient } from "npm:@supabase/supabase-js@2.95.0";
import { selectClick2ApiProviderMessageId } from "./whatsappProviderAcceptance.ts";

const CLICK2API_ENDPOINT = "https://crm.click2api.in/api/v1/messages";

export function providerCredentialsConfigured(): boolean {
  return Boolean(Deno.env.get("CLICK2API_API_KEY")?.trim());
}

export type OperatorReplyRow = {
  id: string;
  lease_token: string;
  message_type: string;
  recipient_phone_e164: string;
  message_body: string;
  template_name: string | null;
  template_language: string | null;
  message_origin: string;
  status: string;
};

export class OperatorReplyDispatchError extends Error {
  constructor(
    readonly code: string,
    message?: string,
    readonly stopBatch = false,
  ) {
    super(message ?? code);
    this.name = "OperatorReplyDispatchError";
  }
}

function parseClaimRow(data: unknown): OperatorReplyRow | null {
  if (!data) return null;
  const row = data as Record<string, unknown>;
  const id = typeof row.id === "string" ? row.id : "";
  const leaseToken = typeof row.lease_token === "string" ? row.lease_token : "";
  if (!id || !leaseToken) return null;
  return {
    id,
    lease_token: leaseToken,
    message_type: String(row.message_type ?? "TEXT"),
    recipient_phone_e164: String(row.recipient_phone_e164 ?? ""),
    message_body: String(row.message_body ?? ""),
    template_name: typeof row.template_name === "string"
      ? row.template_name
      : null,
    template_language: typeof row.template_language === "string"
      ? row.template_language
      : null,
    message_origin: String(row.message_origin ?? "STAFF"),
    status: String(row.status ?? ""),
  };
}

function buildProviderPayload(row: OperatorReplyRow): Record<string, unknown> {
  const to = row.recipient_phone_e164.replace(/^\+/, "");
  if (row.message_type === "TEMPLATE") {
    return {
      messaging_product: "whatsapp",
      to,
      type: "template",
      template: {
        name: row.template_name,
        language: { code: row.template_language },
      },
    };
  }
  return {
    messaging_product: "whatsapp",
    to,
    type: "text",
    text: { body: row.message_body },
  };
}

async function rpcOrThrow<T>(
  label: string,
  promise: PromiseLike<{ data: T; error: { message: string } | null }>,
  stopBatchOnFailure = false,
): Promise<T> {
  let result: { data: T; error: { message: string } | null };
  try {
    result = await promise;
  } catch (error) {
    if (!stopBatchOnFailure) throw error;
    throw new OperatorReplyDispatchError(
      label,
      error instanceof Error ? error.message.slice(0, 240) : label,
      true,
    );
  }
  if (result.error) {
    throw new OperatorReplyDispatchError(
      label,
      result.error.message.slice(0, 240),
      stopBatchOnFailure,
    );
  }
  return result.data;
}

export async function claimNextOperatorReply(
  admin: SupabaseClient,
  workerId: string,
  replyId?: string | null,
): Promise<OperatorReplyRow | null> {
  const data = await rpcOrThrow(
    "CLAIM_FAILED",
    admin.rpc("claim_whatsapp_operator_reply", {
      p_worker_id: workerId,
      p_reply_id: replyId ?? null,
      p_lease_seconds: 60,
    }),
  );
  return parseClaimRow(data);
}

export async function dispatchClaimedOperatorReply(
  admin: SupabaseClient,
  row: OperatorReplyRow,
): Promise<
  { provider_message_id: string; status: string; stopBatch?: boolean }
> {
  const apiKey = Deno.env.get("CLICK2API_API_KEY");
  const token = Deno.env.get("CLICK2API_ACCESS_TOKEN");
  if (!apiKey) {
    await rpcOrThrow(
      "FAIL_NOT_CONFIGURED",
      admin.rpc("fail_whatsapp_operator_reply", {
        p_reply_id: row.id,
        p_lease_token: row.lease_token,
        p_error_code: "PROVIDER_NOT_CONFIGURED",
        p_error_detail: "CLICK2API_API_KEY absent",
        p_acceptance_unknown: false,
      }),
    );
    throw new OperatorReplyDispatchError("PROVIDER_NOT_CONFIGURED");
  }

  // The fence is durable before the external side effect. An uncertain
  // acknowledgement is also a refusal to send, not permission to retry.
  const fenced = await rpcOrThrow(
    "SEND_FENCE_FAILED",
    admin.rpc("begin_click2api_whatsapp_operator_reply_send", {
      p_reply_id: row.id,
      p_lease_token: row.lease_token,
    }),
    true,
  );
  if (fenced !== true) {
    throw new OperatorReplyDispatchError("SEND_FENCE_FAILED", undefined, true);
  }

  let providerResponse: Response;
  try {
    providerResponse = await fetch(CLICK2API_ENDPOINT, {
      method: "POST",
      // A 3xx must never forward the custom apikey header or Bearer
      // credential to a different provider-controlled redirect location.
      redirect: "manual",
      signal: AbortSignal.timeout(20_000),
      headers: {
        "Content-Type": "application/json",
        apikey: apiKey,
        ...(token ? { Authorization: `Bearer ${token}` } : {}),
      },
      body: JSON.stringify(buildProviderPayload(row)),
    });
  } catch (error) {
    await rpcOrThrow(
      "FAIL_NETWORK",
      admin.rpc("fail_whatsapp_operator_reply", {
        p_reply_id: row.id,
        p_lease_token: row.lease_token,
        p_error_code: "NETWORK_TIMEOUT",
        p_error_detail: error instanceof Error ? error.message : String(error),
        p_acceptance_unknown: true,
      }),
      true,
    );
    return {
      provider_message_id: "",
      status: "ACCEPTANCE_UNKNOWN",
      stopBatch: true,
    };
  }

  // Never parse or persist a redirect response body: it cannot establish
  // acceptance, and it may echo sensitive request or credential material.
  const redirectBlocked = providerResponse.status >= 300 &&
    providerResponse.status < 400;
  const providerBody = redirectBlocked
    ? {}
    : await providerResponse.json().catch(() => ({}));
  // Preserve an explicit message ID for exact-match callbacks. The selector
  // falls back to the transport queue ID only when no message ID is supplied.
  const providerId = redirectBlocked
    ? null
    : selectClick2ApiProviderMessageId(providerBody);
  const queueIds = new Set(
    [
      providerBody?.queue_id,
      providerBody?.message?.queue_id,
      providerBody?.response?.queue_id,
    ]
      .filter((id): id is string =>
        typeof id === "string" &&
        /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(id)
      )
      .map((id) => id.toLowerCase()),
  );
  // Conflicting queue identities are ambiguous acceptance, not a resend.
  if (providerResponse.ok && providerId != null && queueIds.size <= 1) {
    try {
      const completed = await rpcOrThrow(
        "COMPLETE_FAILED",
        admin.rpc("complete_click2api_whatsapp_operator_reply", {
          p_reply_id: row.id,
          p_lease_token: row.lease_token,
          p_provider_message_id: String(providerId),
          p_http_status: providerResponse.status,
          p_click2api_queue_id: [...queueIds][0] ?? null,
        }),
      );
      return {
        provider_message_id: String(providerId),
        status: String(
          (completed as Record<string, unknown>).status ?? "ACCEPTED",
        ),
      };
    } catch (completionError) {
      const cause = completionError instanceof Error
        ? completionError.message.slice(0, 200)
        : "unknown";
      // A 2xx may already represent a real customer send. A database
      // conflict or transport failure must never authorize another send.
      await rpcOrThrow(
        "FAIL_ACCEPTANCE_UNKNOWN",
        admin.rpc("fail_whatsapp_operator_reply", {
          p_reply_id: row.id,
          p_lease_token: row.lease_token,
          p_error_code: "PROVIDER_ACCEPTANCE_COMPLETION_FAILED",
          p_error_detail:
            `Click2API accepted HTTP request; completion uncertain: ${cause}`,
          p_acceptance_unknown: true,
        }),
        true,
      );
      return {
        provider_message_id: "",
        status: "ACCEPTANCE_UNKNOWN",
        stopBatch: true,
      };
    }
  }

  // A redirected POST may have been accepted before the redirect was
  // issued. Quarantine it as unknown; neither follow credentials to another
  // host nor permit an automatic replay against the original endpoint.
  const acceptanceUnknown = providerResponse.ok || redirectBlocked;
  const failedRow = await rpcOrThrow(
    "FAIL_PROVIDER",
    admin.rpc("fail_whatsapp_operator_reply", {
      p_reply_id: row.id,
      p_lease_token: row.lease_token,
      p_error_code: redirectBlocked
        ? `HTTP_${providerResponse.status}_REDIRECT_BLOCKED`
        : acceptanceUnknown
        ? `HTTP_${providerResponse.status}_NO_PROVIDER_ID`
        : `HTTP_${providerResponse.status}`,
      p_error_detail: redirectBlocked
        ? "Click2API redirect blocked; provider acceptance unconfirmed"
        : JSON.stringify(providerBody).slice(0, 2000) ||
          "Provider rejected request",
      p_acceptance_unknown: acceptanceUnknown,
    }),
    // If a redirect's quarantine write fails, stop before claiming another
    // recipient even though the RPC error is thrown before a normal outcome.
    acceptanceUnknown,
  );
  const persistedStatus = (failedRow as Record<string, unknown> | null)?.status;
  return {
    provider_message_id: "",
    // HTTP_401 is terminal in the Core RPC. Report the persisted state rather
    // than inventing a retryable result, and stop this tick's remaining claims.
    status: typeof persistedStatus === "string"
      ? persistedStatus
      : acceptanceUnknown
      ? "ACCEPTANCE_UNKNOWN"
      : "FAILED_RETRYABLE",
    stopBatch: providerResponse.status === 401 || acceptanceUnknown,
  };
}

export async function consumeAvailableReplies(
  admin: SupabaseClient,
  workerId: string,
  maxReplies: number,
): Promise<Record<string, unknown>> {
  if (!providerCredentialsConfigured()) {
    return {
      success: false,
      idle: true,
      processed: 0,
      failed: 1,
      errors: ["PROVIDER_NOT_CONFIGURED"],
    };
  }

  let processed = 0;
  let failed = 0;
  const errors: string[] = [];

  for (let index = 0; index < maxReplies; index += 1) {
    let claimed: OperatorReplyRow | null;
    try {
      claimed = await claimNextOperatorReply(admin, workerId);
    } catch (error) {
      const code = error instanceof OperatorReplyDispatchError
        ? error.code
        : "CLAIM_FAILED";
      failed += 1;
      errors.push(code);
      break;
    }

    if (!claimed) {
      return {
        success: failed === 0,
        idle: processed === 0 && failed === 0,
        processed,
        failed,
        errors,
      };
    }

    try {
      const outcome = await dispatchClaimedOperatorReply(admin, claimed);
      if (outcome.status === "ACCEPTANCE_UNKNOWN") {
        failed += 1;
        errors.push("ACCEPTANCE_UNKNOWN");
      } else if (
        outcome.status.startsWith("FAILED") ||
        outcome.status === "FAILED_FINAL"
      ) {
        failed += 1;
        errors.push(outcome.status);
      } else {
        processed += 1;
      }
      // Stop after a credential rejection or any unconfirmed acceptance.
      // Never replay the rejected or uncertain row.
      if (outcome.stopBatch === true) break;
    } catch (error) {
      const code = error instanceof OperatorReplyDispatchError
        ? error.code
        : "DISPATCH_FAILED";
      failed += 1;
      errors.push(code);
      if (
        code === "PROVIDER_NOT_CONFIGURED" ||
        (error instanceof OperatorReplyDispatchError && error.stopBatch)
      ) break;
    }
  }

  return {
    success: failed === 0,
    idle: false,
    processed,
    failed,
    errors,
  };
}
