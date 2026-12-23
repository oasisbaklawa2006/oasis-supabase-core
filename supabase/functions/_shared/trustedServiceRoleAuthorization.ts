import { decodeJwtRole } from "./adminProvisionUser.ts";
import { verifyChallengeToken } from "./whatsappWebhookSecurity.ts";

function timingSafeEqualSecret(candidate: string, expected: string): boolean {
  return verifyChallengeToken(candidate, expected).ok;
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