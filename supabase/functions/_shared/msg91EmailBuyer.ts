// Which account an MSG91-verified email may open a session for.
import type { SupabaseClient } from "https://esm.sh/@supabase/supabase-js@2.45.0";
import { fetchExactEmailRows, ilikeLiteral, sameEmail } from "./literalEmail.ts";

export type AuthTarget = { userId: string; mintEmail: string; isNew: boolean };
type ApplicationRow = { user_id: string | null; resolved_company_id: string | null; contact_email: string | null };
type AccountRow = { id: string; role: string | null; is_active: boolean | null; email: string | null };

const SESSION_ROLES = new Set([
  "PENDING", "PENDING_BUYER", "B2B_BUYER", "BUYER", "CLIENT", "CUSTOMER_USER",
  "SPECIAL_BUYER", "HORECA_BUYER", "WHOLESALE_BUYER", "BULK_BUYER",
]);

const SERVER_FAILURES = new Set([
  "service_role_unavailable", "identity_lookup_failed", "auth_email_bind_failed",
  "auth_creation_failed", "pending_profile_create_failed",
]);

/** Applied to every existing account before a session is minted for it. */
function accountRefusal(row: { role?: unknown; is_active?: unknown } | null | undefined): string | null {
  if (row?.is_active === false) return "inactive_identity";
  const role = String(row?.role || "").trim().toUpperCase();
  return role && !SESSION_ROLES.has(role) ? "employee_identity_conflict" : null;
}

/** An Auth outage is a server fault; only "no such user" says the account is missing. */
function authLookupFailed(error: { status?: number } | null): boolean {
  return Boolean(error) && error?.status !== 404;
}

export function resolverErrorStatus(code: string): number {
  if (SERVER_FAILURES.has(code)) return 500;
  return code.includes("ambiguous") || code.includes("conflict") ? 409 : 403;
}

export async function resolveApprovedBuyer(admin: SupabaseClient, email: string): Promise<AuthTarget | { error: string }> {
  const db = admin;

  const { data: applications, error: appError } = await fetchExactEmailRows<ApplicationRow>(
    (from, to) =>
      db.from("b2b_applications")
        .select("id,user_id,resolved_company_id,contact_email,reviewed_at,created_at")
        .eq("status", "approved")
        .ilike("contact_email", ilikeLiteral(email))
        .order("reviewed_at", { ascending: false, nullsFirst: false })
        .order("created_at", { ascending: false })
        .order("id")
        .range(from, to),
    (row) => row.contact_email,
    email,
  );

  if (appError) {
    console.error("[msg91-email-session] application lookup failed", appError.message);
    return { error: "identity_lookup_failed" };
  }
  if (!applications.length) return { error: "approved_buyer_not_found" };

  const companyIds = new Set(applications.map((row) => row.resolved_company_id).filter(Boolean).map(String));
  const boundIds = new Set(applications.map((row) => row.user_id).filter(Boolean).map(String));
  if (companyIds.size > 1 || boundIds.size > 1) return { error: "ambiguous_email_identity" };
  if (!applications[0].resolved_company_id) return { error: "approved_application_incomplete" };

  if (boundIds.size === 1) {
    const userId = [...boundIds][0];
    const { data: account, error: accountError } = await db.from("users")
      .select("role,is_active").eq("id", userId).maybeSingle();
    if (accountError) return { error: "identity_lookup_failed" };
    const refusal = accountRefusal(account);
    if (refusal) return { error: refusal };
    const { data: authData, error: authError } = await admin.auth.admin.getUserById(userId);
    if (authLookupFailed(authError)) return { error: "identity_lookup_failed" };
    if (!authData?.user) return { error: "bound_auth_identity_missing" };
    const mintEmail = authData.user.email?.trim();
    if (!mintEmail) {
      const { error: bindError } = await admin.auth.admin.updateUserById(userId, { email, email_confirm: true });
      if (bindError) return { error: "auth_email_bind_failed" };
      return { userId, mintEmail: email, isNew: false };
    }
    // The session belongs to whoever owns the Auth email, so it must be the verified one.
    if (!sameEmail(mintEmail, email)) return { error: "auth_email_mismatch_conflict" };
    return { userId, mintEmail, isNew: false };
  }

  const { data: publicUsers, error: publicError } = await fetchExactEmailRows<AccountRow>(
    (from, to) =>
      db.from("users").select("id,role,is_active,email")
        .ilike("email", ilikeLiteral(email)).order("id").range(from, to),
    (row) => row.email,
    email,
  );
  if (publicError) return { error: "identity_lookup_failed" };

  const distinctIds = [...new Set(publicUsers.map((row) => row.id).filter(Boolean).map(String))];
  if (distinctIds.length > 1) return { error: "ambiguous_email_identity" };

  if (distinctIds.length === 1) {
    const candidate = publicUsers.find((row) => String(row.id) === distinctIds[0]);
    const refusal = accountRefusal(candidate);
    if (refusal) return { error: refusal };
    const { data: authData, error: authError } = await admin.auth.admin.getUserById(distinctIds[0]);
    if (authLookupFailed(authError)) return { error: "identity_lookup_failed" };
    if (authData?.user) {
      const authEmail = authData.user.email?.trim();
      if (authEmail && !sameEmail(authEmail, email)) return { error: "auth_email_mismatch_conflict" };
      const mintEmail = authEmail || email;
      if (!authEmail) {
        const { error: bindError } = await admin.auth.admin.updateUserById(distinctIds[0], { email, email_confirm: true });
        if (bindError) return { error: "auth_email_bind_failed" };
      }
      return { userId: distinctIds[0], mintEmail, isNew: false };
    }
  }

  const { data: created, error: createError } = await admin.auth.admin.createUser({
    email,
    email_confirm: true,
  });
  if (createError || !created?.user) {
    console.error("[msg91-email-session] auth creation failed", createError?.message || "missing_user");
    const duplicate = createError?.code === "email_exists" || /already (been )?registered/i.test(createError?.message || "");
    return { error: duplicate ? "email_identity_conflict" : "auth_creation_failed" };
  }

  const { error: pendingError } = await admin.from("users").upsert(
    { id: created.user.id, email, role: "PENDING", is_active: true, invite_status: "pending" },
    { onConflict: "id", ignoreDuplicates: true },
  );
  if (pendingError) return { error: "pending_profile_create_failed" };

  return { userId: created.user.id, mintEmail: email, isNew: true };
}
