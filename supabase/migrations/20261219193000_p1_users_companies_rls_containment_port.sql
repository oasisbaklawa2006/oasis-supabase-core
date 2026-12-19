BEGIN;

-- A. public.users: close permissive bypasses and self-escalation holes
DROP POLICY IF EXISTS "OASIS_ADMIN_FULL_CONTROL" ON public.users;
DROP POLICY IF EXISTS "Admins can update users" ON public.users;

DROP POLICY IF EXISTS "users_self_insert_pending_only" ON public.users;
CREATE POLICY "users_self_insert_pending_only"
  ON public.users
  FOR INSERT
  TO authenticated
  WITH CHECK (
    id = auth.uid()
    AND role = 'PENDING'
    AND company_id IS NULL
    AND deleted_at IS NULL
    AND is_active IS NOT DISTINCT FROM true
    AND is_sales_executive IS NOT DISTINCT FROM false
    AND commission_rate_percentage IS NOT DISTINCT FROM 2.0
    AND invite_status IS NOT DISTINCT FROM 'active'
  );

DROP FUNCTION IF EXISTS public.users_self_update_authority_unchanged(
  uuid, text, uuid, boolean, boolean, numeric, text, timestamptz
);

CREATE OR REPLACE FUNCTION public.users_self_update_authority_unchanged(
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
) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.users_self_update_authority_unchanged(
  text, uuid, boolean, boolean, numeric, text, timestamptz
) TO authenticated;

-- Remove the older permissive self-update policy before installing the pinned check.
DROP POLICY IF EXISTS "Users update self or admins update all" ON public.users;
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

DROP POLICY IF EXISTS "users_admin_full_management" ON public.users;
CREATE POLICY "users_admin_full_management"
  ON public.users
  FOR ALL
  TO authenticated
  USING (get_user_role(auth.uid()) = ANY (ARRAY['ADMIN', 'SUPER_ADMIN']))
  WITH CHECK (get_user_role(auth.uid()) = ANY (ARRAY['ADMIN', 'SUPER_ADMIN']));

-- B. public.companies: close unconditional INSERT bypass
DROP POLICY IF EXISTS "OASIS_AUTH_INSERT_BYPASS" ON public.companies;

DROP POLICY IF EXISTS "companies_staff_insert" ON public.companies;
CREATE POLICY "companies_staff_insert"
  ON public.companies
  FOR INSERT
  TO authenticated
  WITH CHECK (
    is_internal_staff(auth.uid())
    AND upper(get_user_role(auth.uid())) <> 'SALES_EXECUTIVE'
  );

COMMIT;