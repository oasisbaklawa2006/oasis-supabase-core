type PolicyClient = {
  rpc(
    name: string,
    args: Record<string, unknown>,
  ): PromiseLike<{ data: unknown; error: unknown }>;
};

/**
 * Core contact policy for senders that call the provider directly instead of
 * using the governed reply outbox. Returns null when free-form content may be
 * sent, or the reason it may not. An unreadable policy is a refusal.
 */
export function whatsappSendBlock(
  admin: unknown,
  phone: string,
): Promise<string | null> {
  // Start with a resolved promise so synchronous RPC throws and rejected
  // promises both reach the terminal fail-closed handler.
  return Promise.resolve()
    .then(() =>
      (admin as PolicyClient).rpc("whatsapp_phone_send_block_v1", {
        p_phone: phone,
      })
    )
    .then(({ data, error }) => {
      // Only an explicit success response can authorize a send.
      if (error !== null) return "WA_SEND_POLICY_UNAVAILABLE";
      if (data === null) return null;
      return typeof data === "string" && data
        ? data
        : "WA_SEND_POLICY_UNAVAILABLE";
    })
    .catch(() => "WA_SEND_POLICY_UNAVAILABLE");
}
