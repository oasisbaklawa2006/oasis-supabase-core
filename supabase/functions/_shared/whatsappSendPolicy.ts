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
export async function whatsappSendBlock(
  // deno-lint-ignore no-explicit-any
  admin: any,
  phone: string,
): Promise<string | null> {
  try {
    const { data, error } = await (admin as PolicyClient).rpc(
      "whatsapp_phone_send_block_v1",
      { p_phone: phone },
    );
    if (error) return "WA_SEND_POLICY_UNAVAILABLE";
    if (data === null) return null;
    return typeof data === "string" && data
      ? data
      : "WA_SEND_POLICY_UNAVAILABLE";
  } catch {
    return "WA_SEND_POLICY_UNAVAILABLE";
  }
}
