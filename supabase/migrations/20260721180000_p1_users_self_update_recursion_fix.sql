-- P1 corrective fix: remove same-table subqueries from the users self-update
-- RLS policy to eliminate a same-relation recursion risk.
--
-- Found by an independent security-diff review of 63a3714.
-- "users_self_update_no_authority_change" (20260721150000) pinned every
-- authority column via inline scalar subqueries directly against
-- public.users, e.g.:
--
--   role IS NOT DISTINCT FROM (SELECT u.role FROM public.users u WHERE u.id = auth.uid())
--
-- A policy on table X whose USING/WITH CHECK expression queries table X
-- directly (not through a function that bypasses RLS) is a well-documented
-- Postgres/Supabase RLS hazard: evaluating the policy requires Postgres to
-- apply row-security to the inner reference to the same relation, and
-- Postgres's row-security machinery treats a policy's direct self-reference
-- to its own table as a self-referential expansion and raises
-- `infinite recursion detected in policy for relation "users"` — this is a
-- real, previously-observed failure mode with this exact shape of policy,
-- independent of whether the subquery is logically guaranteed to touch at
-- most one row. It is why Supabase's own RLS documentation recommends
-- wrapping any same-table lookup used inside a policy in a SECURITY
-- DEFINER function instead of writing the subquery inline.
--
-- This migration does not change what the policy allows — it replaces the
-- inline subqueries with a call to a new SECURITY DEFINER helper function
-- that performs the identical comparison, using the exact same pattern
-- already relied upon (and already used inside a policy ON public.users
-- itself — see "users_admin_full_management", 20260721150000) by
-- get_user_role()/is_internal_staff(): a SECURITY DEFINER function's
-- internal query against public.users runs as the function's owner, not
-- the calling session, so it bypasses RLS for that internal read entirely
-- — no policy is re-evaluated, so there is nothing to recurse into.
--
-- Function design notes (per review requirements):
--   - LANGUAGE sql, not plpgsql with EXECUTE — no dynamic SQL anywhere.
--   - Every column referenced is a literal identifier in the function
--     body; no caller-controlled relation or column names are accepted as
--     arguments (all parameters are typed VALUES: uuid/text/boolean/
--     numeric/timestamptz, never identifiers).
--   - `SET search_path = public` is pinned, matching every other
--     SECURITY DEFINER helper already in use on these tables
--     (get_user_role, is_internal_staff, is_admin per the containment
--     plan's re-read of their definitions), mitigating search_path
--     injection against a SECURITY DEFINER function.
--   - `_user_id` is always supplied by the policy itself as `auth.uid()`
--     (see the CREATE POLICY below) — an authenticated caller has no way
--     to pass a different value, so this is not a caller-controlled
--     identity check.
--   - Ownership/RLS-bypass assumption: this function bypasses RLS on its
--     internal query only if its owner (whoever runs this migration —
--     conventionally `postgres`/`supabase_admin` in this project, per
--     Supabase's standard migration-apply role) also owns or otherwise
--     bypasses RLS on public.users. This is the same, already-relied-upon
--     assumption underlying get_user_role()/is_internal_staff(), which
--     already read public.users successfully from a policy on this exact
--     table (users_admin_full_management) — this migration does not
--     introduce a new trust assumption, only extends the same one.
--   - Admin-tier management is untouched: "users_admin_full_management"
--     is a separate policy, not modified by this migration, so verified
--     admin sessions keep full row management via that policy regardless
--     of anything in this one.

BEGIN;

CREATE OR REPLACE FUNCTION public.users_self_update_authority_unchanged(
  _user_id uuid,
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
SET search_path = public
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
  WHERE u.id = _user_id;
$$;

GRANT EXECUTE ON FUNCTION public.users_self_update_authority_unchanged(
  uuid, text, uuid, boolean, boolean, numeric, text, timestamptz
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
      auth.uid(),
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
