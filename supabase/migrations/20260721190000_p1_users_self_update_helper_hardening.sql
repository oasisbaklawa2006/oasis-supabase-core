-- P1 corrective fix: harden users_self_update_authority_unchanged against a
-- cross-user boolean oracle.
--
-- Found by an independent security-diff review of b7cadd4.
-- 20260721180000_p1_users_self_update_recursion_fix.sql introduced
-- public.users_self_update_authority_unchanged(_user_id uuid, ...) to fix a
-- same-table RLS recursion risk. That function was SECURITY DEFINER (so it
-- reads public.users bypassing RLS) and accepted the target row's id as a
-- caller-supplied argument. Only the CREATE POLICY in that migration ever
-- called it with auth.uid() — but the function itself did not enforce
-- that. Postgres grants EXECUTE on every newly created function to PUBLIC
-- by default unless explicitly revoked, and that migration only added a
-- GRANT to `authenticated`, never a REVOKE from PUBLIC. Combined, any
-- session able to call the function directly (a bare
-- `SELECT public.users_self_update_authority_unchanged('<any-uuid>',
-- 'ADMIN', NULL, true, false, 2.0, 'active', NULL)`) could use its true/
-- false result as a boolean oracle to probe another user's exact stored
-- role/company_id/is_active/is_sales_executive/commission_rate_percentage/
-- invite_status/deleted_at values one field-guess at a time, entirely
-- independent of the RLS policy the function was written to serve. This
-- is a new information-disclosure surface introduced by the recursion fix
-- itself, not present before it.
--
-- Fix: the function no longer accepts a target id at all. It resolves the
-- row to compare against internally, via auth.uid(), exactly like every
-- other identity-bound helper on these tables (get_user_role(), which is
-- always called as get_user_role(auth.uid()) at every call site, never
-- with another session's id). This makes the "which row" question
-- structurally impossible for a caller to redirect — there is no longer
-- any parameter through which to name a different target user, so even a
-- session that could call this function directly could only ever learn
-- facts about ITS OWN row (which it can already see via the existing
-- "Admins can view all users" self-select branch, so this discloses
-- nothing new even in the worst case).
--
-- Because Postgres requires an exact signature match to replace a
-- function, and this migration changes the parameter list (drops
-- `_user_id uuid`), the OLD 8-argument overload is explicitly DROPped
-- first — CREATE OR REPLACE alone would have left the vulnerable
-- 8-argument version callable as an orphaned second overload.
--
-- Additional hardening applied, per review requirements:
--   - `REVOKE ALL ... FROM PUBLIC` is now explicit (closing the default
--     PUBLIC grant that the prior migration never revoked), followed by a
--     minimal `GRANT EXECUTE ... TO authenticated` — the only role that
--     ever needs to call this (the self-update policy runs as
--     `authenticated`). `anon`/`service_role`/every other role therefore
--     has no execute privilege on it.
--   - `search_path` is hardened from `SET search_path = public` to
--     `SET search_path = ''` (empty) — the strongest available setting.
--     This is safe here because the function's only object reference,
--     `public.users`, is already fully schema-qualified in the function
--     body, and Postgres always implicitly searches `pg_catalog` (for the
--     built-in types/operators used: uuid, text, boolean, numeric,
--     timestamptz, IS NOT DISTINCT FROM) regardless of search_path, so
--     nothing in this function's body depends on an implicit schema
--     lookup that `search_path = ''` would break.
--   - Every object reference remains schema-qualified (`public.users`,
--     `public.users_self_update_authority_unchanged`); no dynamic SQL is
--     introduced (still LANGUAGE sql, no EXECUTE).
--   - Function ownership: whoever applies this migration becomes the
--     function's owner, same as 20260721180000 — this migration does not
--     independently verify that ownership against the live project (no DB
--     access in this environment); see the implementation report for this
--     standing limitation.
--
-- This migration does not change what the self-update policy allows for
-- any legitimate caller — self-updates and admin-tier management behave
-- identically. It only removes the ability to invoke the comparison
-- against a different user's row and closes the accidental PUBLIC grant.

BEGIN;

DROP FUNCTION IF EXISTS public.users_self_update_authority_unchanged(
  uuid, text, uuid, boolean, boolean, numeric, text, timestamptz
);

CREATE FUNCTION public.users_self_update_authority_unchanged(
  _role text,
  _company_id uuid,
  _is_active boolean,
  _is_sales_executive boolean,
  _commission_rate_percentage numeric,
  _invite_status text,
  _deleted_at timestamptz
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT
    _role IS NOT DISTINCT FROM u.role
    AND _company_id IS NOT DISTINCT FROM u.company_id
    AND _is_active IS NOT DISTINCT FROM u.is_active
    AND _is_sales_executive IS NOT DISTINCT FROM u.is_sales_executive
    AND _commission_rate_percentage IS NOT DISTINCT FROM u.commission_rate_percentage
    AND _invite_status IS NOT DISTINCT FROM u.invite_status
    AND _deleted_at IS NOT DISTINCT FROM u.deleted_at
  FROM public.users u
  WHERE u.id = auth.uid();
$$;

REVOKE ALL ON FUNCTION public.users_self_update_authority_unchanged(
  text, uuid, boolean, boolean, numeric, text, timestamptz
) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.users_self_update_authority_unchanged(
  text, uuid, boolean, boolean, numeric, text, timestamptz
) TO authenticated;

DROP POLICY IF EXISTS "users_self_update_no_authority_change" ON public.users;
CREATE POLICY "users_self_update_no_authority_change"
  ON public.users
  FOR UPDATE
  TO authenticated
  USING (id = auth.uid())
  WITH CHECK (
    id = auth.uid()
    AND public.users_self_update_authority_unchanged(
      role,
      company_id,
      is_active,
      is_sales_executive,
      commission_rate_percentage,
      invite_status,
      deleted_at
    )
  );

COMMIT;
