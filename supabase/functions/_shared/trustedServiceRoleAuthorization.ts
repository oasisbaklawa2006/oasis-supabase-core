import { decodeJwtRole } from "./adminProvisionUser.ts";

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

  return decodeJwtRole(token) === "service_role";
};