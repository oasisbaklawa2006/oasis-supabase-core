function timingSafeEqualSecret(candidate: string, expected: string): boolean {
  const encoder = new TextEncoder();
  const left = encoder.encode(candidate);
  const right = encoder.encode(expected);
  if (left.length !== right.length) return false;
  let diff = 0;
  for (let i = 0; i < left.length; i += 1) diff |= left[i] ^ right[i];
  return diff === 0;
}

/**
 * Accepts a service_role JWT after Supabase verify_jwt has already validated
 * the token signature and project scope at the Edge gateway, or a configured
 * internal service secret (including modern sb_secret_* keys) forwarded on the
 * Authorization bearer by trusted internal callers.
 */
export const trustedServiceRoleAuthorization = (
  authorization: string,
  configuredServiceSecret = "",
): boolean => {
  const match = authorization.trim().match(/^Bearer\s+([^\s]+)$/i);
  if (!match) return false;

  const token = match[1];
  const secret = configuredServiceSecret.trim();
  if (secret && timingSafeEqualSecret(token, secret)) {
    return true;
  }

  const parts = token.split(".");
  if (parts.length !== 3) return false;

  try {
    const encoded = parts[1].replace(/-/g, "+").replace(/_/g, "/");
    const padded = encoded.padEnd(Math.ceil(encoded.length / 4) * 4, "=");
    const decoded = atob(padded);
    const bytes = Uint8Array.from(
      decoded,
      (character) => character.charCodeAt(0),
    );
    const payload = JSON.parse(new TextDecoder().decode(bytes));

    return Boolean(
      payload &&
        typeof payload === "object" &&
        !Array.isArray(payload) &&
        (payload as Record<string, unknown>).role === "service_role",
    );
  } catch {
    return false;
  }
};