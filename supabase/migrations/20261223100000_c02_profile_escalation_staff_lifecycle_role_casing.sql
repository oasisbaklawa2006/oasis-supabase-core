-- C-02: profiles privilege escalation, soft-delete enforcement, governed staff
-- lifecycle RPCs, and role-casing fixes. New migration only; no history rewritten.

BEGIN;

-- ---------------------------------------------------------------------------
-- A2-4: shared authority helpers reject deactivated / soft-deleted accounts.
-- G-04/G-10: is_admin() compares roles case-insensitively.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.is_admin()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT EXISTS (
    SELECT 1
    FROM public.users u
    WHERE u.id = auth.uid()
      AND upper(u.role) IN ('SUPER_ADMIN', 'ADMIN')
      AND u.is_active IS TRUE
      AND u.deleted_at IS NULL
  );
$function$;

CREATE OR REPLACE FUNCTION public.is_internal_staff(_user_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select exists (
    select 1 from public.users
    where id = _user_id
      and is_active is true
      and deleted_at is null
      and public.is_staff_role(role)
  );
$function$;

CREATE OR REPLACE FUNCTION public.get_user_role(_user_id uuid)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  -- Deactivated or soft-deleted accounts resolve to the sentinel 'DEACTIVATED',
  -- never NULL: callers written as `role NOT IN (...)` would fail open on NULL.
  SELECT CASE
    WHEN EXISTS (
      SELECT 1 FROM public.users u
      WHERE u.id = _user_id AND (u.is_active IS FALSE OR u.deleted_at IS NOT NULL)
    ) THEN 'DEACTIVATED'
    ELSE COALESCE(
    (
      SELECT upper(r.role_key)
      FROM public.user_role_map urm
      JOIN public.roles r ON r.id = urm.role_id
      WHERE urm.user_id = _user_id
      ORDER BY
        CASE upper(r.role_key)
          WHEN 'SUPER_ADMIN' THEN 1
          WHEN 'ADMIN' THEN 2
          WHEN 'FINANCE_HEAD' THEN 3
          WHEN 'OPERATIONS_MANAGER' THEN 4
          WHEN 'PRODUCTION_MANAGER' THEN 5
          WHEN 'FINANCE_EXEC' THEN 6
          WHEN 'DISPATCH_MANAGER' THEN 7
          WHEN 'STORE_INCHARGE' THEN 8
          WHEN 'SUPPORT_EXECUTIVE' THEN 9
          WHEN 'SALES_EXECUTIVE' THEN 10
          ELSE 99
        END
      LIMIT 1
    ),
    (SELECT upper(role) FROM public.users WHERE id = _user_id LIMIT 1)
  )
  END
$function$;

CREATE OR REPLACE FUNCTION public.accept_production_job(p_job_id uuid, p_batch_number text, p_correlation_id text)
 RETURNS production_jobs
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_job public.production_jobs%ROWTYPE;
BEGIN
  SELECT role INTO v_actor_role FROM public.users WHERE id = v_actor_id AND is_active IS TRUE AND deleted_at IS NULL;
  IF v_actor_id IS NULL OR NOT public.is_staff_role(v_actor_role) THEN
    RAISE EXCEPTION 'Not authorised' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_job FROM public.production_jobs WHERE id = p_job_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Production job not found'; END IF;
  IF public.role_canonical_department(v_actor_role) IS DISTINCT FROM v_job.canonical_department
     AND upper(coalesce(v_actor_role,'')) NOT IN ('SUPER_ADMIN','ADMIN','OPERATIONS_MANAGER','PRODUCTION_MANAGER') THEN
    RAISE EXCEPTION 'Actor is not authorised for department %', v_job.canonical_department USING ERRCODE = '42501';
  END IF;
  IF v_job.status = 'accepted' THEN
    RETURN v_job; -- idempotent replay
  END IF;
  IF v_job.status <> 'pending' THEN
    RAISE EXCEPTION 'Job is not pending';
  END IF;

  UPDATE public.production_jobs
  SET status = 'accepted', assigned_to = v_actor_id,
      batch_number = coalesce(p_batch_number, batch_number), updated_at = now()
  WHERE id = p_job_id
  RETURNING * INTO v_job;

  RETURN v_job;
END;
$function$;

CREATE OR REPLACE FUNCTION public.start_production_job(p_job_id uuid, p_correlation_id text)
 RETURNS production_jobs
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_job public.production_jobs%ROWTYPE;
BEGIN
  SELECT role INTO v_actor_role FROM public.users WHERE id = v_actor_id AND is_active IS TRUE AND deleted_at IS NULL;
  IF v_actor_id IS NULL OR NOT (public.is_staff_role(v_actor_role)) THEN
    RAISE EXCEPTION 'Not authorised' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_job FROM public.production_jobs WHERE id = p_job_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Production job not found'; END IF;

  IF public.role_canonical_department(v_actor_role) IS DISTINCT FROM v_job.canonical_department
     AND upper(coalesce(v_actor_role,'')) NOT IN ('SUPER_ADMIN','ADMIN','OPERATIONS_MANAGER','PRODUCTION_MANAGER') THEN
    RAISE EXCEPTION 'Actor is not authorised for department %', v_job.canonical_department USING ERRCODE = '42501';
  END IF;
  IF v_job.status = 'in_production' THEN
    RETURN v_job; -- idempotent replay: already started
  END IF;
  IF v_job.status NOT IN ('pending', 'accepted') THEN
    RAISE EXCEPTION 'Job is not in a startable state';
  END IF;

  UPDATE public.production_jobs
  SET status = 'in_production', stage = 'processing', started_at = now(),
      assigned_to = coalesce(assigned_to, v_actor_id), updated_at = now()
  WHERE id = p_job_id
  RETURNING * INTO v_job;

  RETURN v_job;
END;
$function$;

-- ---------------------------------------------------------------------------
-- G-01: only admins may change authority/commercial columns on profiles.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.prevent_profile_privilege_escalation()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
begin
  if current_user in ('postgres', 'service_role') or public.is_admin() then
    return new;
  end if;

  if public.is_internal_staff(auth.uid()) then
    if new.id is distinct from old.id
       or upper(new.role) is distinct from upper(old.role)
       or new.company_id is distinct from old.company_id
       or new.price_tier is distinct from old.price_tier
       or new.credit_limit is distinct from old.credit_limit then
      raise exception 'PROFILE_AUTHORITY_FIELDS_REQUIRE_ADMIN' using errcode = '42501';
    end if;
    return new;
  end if;

  new.role := old.role;
  new.is_approved := old.is_approved;
  new.status := old.status;
  new.price_tier := old.price_tier;
  new.company_id := old.company_id;
  new.credit_limit := old.credit_limit;
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION public.prevent_profile_insert_privilege_escalation()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
begin
  if current_user in ('postgres', 'service_role') or public.is_admin() then
    return new;
  end if;

  new.role := 'pending_buyer';
  new.is_approved := false;
  new.status := 'pending';
  new.company_id := null;
  new.price_tier := null;
  new.credit_limit := 0;
  return new;
end;
$function$;

-- FOR ALL allowed any staff member to delete a profile and re-insert it.
-- Staff keep UPDATE (column-guarded above); INSERT/DELETE are admin-only.
DROP POLICY IF EXISTS "Staff manage profiles" ON public.profiles;
CREATE POLICY "Staff manage profiles" ON public.profiles
  FOR UPDATE TO authenticated
  USING (public.is_internal_staff(auth.uid()))
  WITH CHECK (public.is_internal_staff(auth.uid()));

DROP POLICY IF EXISTS "Admin full access" ON public.profiles;
CREATE POLICY "Admin full access" ON public.profiles
  FOR ALL TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());

DROP POLICY IF EXISTS "Users read own profile only" ON public.profiles;
CREATE POLICY "Users read own profile only" ON public.profiles
  FOR SELECT TO authenticated
  USING (
    id = auth.uid()
    OR EXISTS (
      SELECT 1 FROM public.users u
      WHERE u.id = auth.uid()
        AND u.is_active IS NOT FALSE
        AND u.deleted_at IS NULL
        AND lower(u.role) = ANY (ARRAY[
          'admin', 'super_admin', 'finance_head', 'finance_exec', 'operations_manager',
          'dispatch_head', 'sales_executive', 'support_executive', 'store_incharge',
          'production_manager', 'dispatch_manager', 'security_control', 'catalogue_contributor'
        ])
    )
  );

-- ---------------------------------------------------------------------------
-- G-04/G-10: role-casing fixes on admin policies.
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "Admins manage companies" ON public.companies;
CREATE POLICY "Admins manage companies" ON public.companies
  FOR ALL TO authenticated
  USING (upper(public.get_user_role(auth.uid())) = ANY (ARRAY['ADMIN','SUPER_ADMIN']))
  WITH CHECK (upper(public.get_user_role(auth.uid())) = ANY (ARRAY['ADMIN','SUPER_ADMIN']));
DROP POLICY IF EXISTS "Admins manage commission_payouts" ON public.commission_payouts;
CREATE POLICY "Admins manage commission_payouts" ON public.commission_payouts
  FOR ALL TO authenticated
  USING (upper(public.get_user_role(auth.uid())) = ANY (ARRAY['ADMIN','SUPER_ADMIN','FINANCE_HEAD']))
  WITH CHECK (upper(public.get_user_role(auth.uid())) = ANY (ARRAY['ADMIN','SUPER_ADMIN','FINANCE_HEAD']));
DROP POLICY IF EXISTS "Admins manage archive_logs" ON public.archive_logs;
CREATE POLICY "Admins manage archive_logs" ON public.archive_logs
  FOR ALL TO authenticated
  USING (upper(public.get_user_role(auth.uid())) = ANY (ARRAY['ADMIN','SUPER_ADMIN']))
  WITH CHECK (upper(public.get_user_role(auth.uid())) = ANY (ARRAY['ADMIN','SUPER_ADMIN']));
DROP POLICY IF EXISTS "Admins manage starter packs" ON public.starter_packs;
CREATE POLICY "Admins manage starter packs" ON public.starter_packs
  FOR ALL TO authenticated
  USING (upper(public.get_user_role(auth.uid())) = ANY (ARRAY['ADMIN','SUPER_ADMIN']))
  WITH CHECK (upper(public.get_user_role(auth.uid())) = ANY (ARRAY['ADMIN','SUPER_ADMIN']));
DROP POLICY IF EXISTS "Admins manage product_tags" ON public.product_tags;
CREATE POLICY "Admins manage product_tags" ON public.product_tags
  FOR ALL TO authenticated
  USING (upper(public.get_user_role(auth.uid())) = ANY (ARRAY['ADMIN','SUPER_ADMIN']))
  WITH CHECK (upper(public.get_user_role(auth.uid())) = ANY (ARRAY['ADMIN','SUPER_ADMIN']));
-- Lower-case duplicate of the policy above.
DROP POLICY IF EXISTS "Admin full access to tags" ON public.product_tags;
DROP POLICY IF EXISTS "Admins manage retry policies" ON public.retry_policies;
CREATE POLICY "Admins manage retry policies" ON public.retry_policies
  FOR ALL TO authenticated
  USING (upper(public.get_user_role(auth.uid())) = ANY (ARRAY['ADMIN','SUPER_ADMIN']))
  WITH CHECK (upper(public.get_user_role(auth.uid())) = ANY (ARRAY['ADMIN','SUPER_ADMIN']));
DROP POLICY IF EXISTS "Admins manage dead letters" ON public.dead_letter_entries;
CREATE POLICY "Admins manage dead letters" ON public.dead_letter_entries
  FOR ALL TO authenticated
  USING (upper(public.get_user_role(auth.uid())) = ANY (ARRAY['ADMIN','SUPER_ADMIN']))
  WITH CHECK (upper(public.get_user_role(auth.uid())) = ANY (ARRAY['ADMIN','SUPER_ADMIN']));
DROP POLICY IF EXISTS "Admins manage moq_rules" ON public.moq_rules;
CREATE POLICY "Admins manage moq_rules" ON public.moq_rules
  FOR ALL TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());
DROP POLICY IF EXISTS "Admins manage exchange_rates" ON public.exchange_rates;
CREATE POLICY "Admins manage exchange_rates" ON public.exchange_rates
  FOR ALL TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());
DROP POLICY IF EXISTS "Admins manage pricing_slabs" ON public.pricing_slabs;
CREATE POLICY "Admins manage pricing_slabs" ON public.pricing_slabs
  FOR ALL TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());
DROP POLICY IF EXISTS "Admins manage user_role_map" ON public.user_role_map;
CREATE POLICY "Admins manage user_role_map" ON public.user_role_map
  FOR ALL TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());
DROP POLICY IF EXISTS "Admins manage roles" ON public.roles;
CREATE POLICY "Admins manage roles" ON public.roles
  FOR ALL TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());
DROP POLICY IF EXISTS "Admins manage permissions" ON public.permissions;
CREATE POLICY "Admins manage permissions" ON public.permissions
  FOR ALL TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());
DROP POLICY IF EXISTS "Admins manage role_permission_map" ON public.role_permission_map;
CREATE POLICY "Admins manage role_permission_map" ON public.role_permission_map
  FOR ALL TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());
DROP POLICY IF EXISTS "Admins manage portal_access_invites" ON public.portal_access_invites;
CREATE POLICY "Admins manage portal_access_invites" ON public.portal_access_invites
  FOR ALL TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());
DROP POLICY IF EXISTS "Admins manage factory_holidays" ON public.factory_holidays;
CREATE POLICY "Admins manage factory_holidays" ON public.factory_holidays
  FOR ALL TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());
DROP POLICY IF EXISTS "Admins manage system_settings" ON public.system_settings;
CREATE POLICY "Admins manage system_settings" ON public.system_settings
  FOR ALL TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());
DROP POLICY IF EXISTS "Admins manage notification_events" ON public.notification_events;
CREATE POLICY "Admins manage notification_events" ON public.notification_events
  FOR ALL TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());

-- ---------------------------------------------------------------------------
-- G-03/G-10a: governed staff lifecycle.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.deactivate_staff_v1(p_user_id uuid, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid := auth.uid();
  v_reason text := nullif(btrim(p_reason), '');
  v_user public.users%ROWTYPE;
  v_profile jsonb;
  v_roles text[];
  v_now timestamptz := now();
BEGIN
  IF v_actor IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'STAFF_ADMIN_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_user_id IS NULL OR v_reason IS NULL THEN
    RAISE EXCEPTION 'USER_AND_REASON_REQUIRED' USING ERRCODE = '22023';
  END IF;
  IF p_user_id = v_actor THEN
    RAISE EXCEPTION 'CANNOT_DEACTIVATE_SELF' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_user FROM public.users WHERE id = p_user_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'USER_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;

  SELECT coalesce(array_agg(upper(x.role_key)), ARRAY[]::text[]) INTO v_roles
  FROM (
    SELECT v_user.role AS role_key
    UNION
    SELECT r.role_key FROM public.user_role_map m
    JOIN public.roles r ON r.id = m.role_id
    WHERE m.user_id = p_user_id
  ) x;

  IF upper(v_user.role) = 'DEACTIVATED' AND v_user.is_active IS FALSE THEN
    RETURN jsonb_build_object('user_id', p_user_id, 'status', 'deactivated', 'changed', false);
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM unnest(v_roles) AS t(role_key)
    WHERE public.is_staff_role(t.role_key)
       OR EXISTS (SELECT 1 FROM public.staff_provisionable_roles s WHERE upper(s.role_key) = t.role_key)
  ) THEN
    RAISE EXCEPTION 'TARGET_IS_NOT_STAFF' USING ERRCODE = '22023';
  END IF;
  IF v_roles && ARRAY['SUPER_ADMIN', 'OWNER', 'ADMIN']
     AND upper(coalesce((SELECT role FROM public.users WHERE id = v_actor), '')) <> 'SUPER_ADMIN' THEN
    RAISE EXCEPTION 'SUPER_ADMIN_REQUIRED_FOR_PRIVILEGED_TARGET' USING ERRCODE = '42501';
  END IF;

  SELECT to_jsonb(p) INTO v_profile FROM public.profiles p WHERE p.id = p_user_id FOR UPDATE;

  -- A non-staff role keeps enforce_profile_approval_for_staff from re-approving.
  UPDATE public.users
  SET role = 'deactivated',
      is_active = false,
      deleted_at = coalesce(deleted_at, v_now),
      invite_status = 'revoked',
      company_id = NULL,
      is_sales_executive = false
  WHERE id = p_user_id;

  UPDATE public.profiles
  SET role = 'deactivated',
      is_approved = false,
      status = 'rejected',
      company_id = NULL,
      price_tier = NULL,
      credit_limit = 0
  WHERE id = p_user_id;

  DELETE FROM public.user_role_map WHERE user_id = p_user_id;
  UPDATE public.org_memberships SET status = 'ended', updated_at = v_now
  WHERE user_id = p_user_id AND status <> 'ended';

  -- Block new sign-ins and token refresh. Already-issued access tokens stay
  -- valid until expiry but fail every role check above.
  UPDATE auth.users SET banned_until = v_now + interval '100 years' WHERE id = p_user_id;
  DELETE FROM auth.sessions WHERE user_id = p_user_id;
  DELETE FROM auth.refresh_tokens WHERE user_id = p_user_id::text;

  INSERT INTO public.audit_logs
    (actor_id, module_name, entity_name, entity_id, action_type, old_value, new_value, reason, risk_level)
  VALUES (
    v_actor, 'UserAdmin', 'users', p_user_id::text, 'STAFF_DEACTIVATED',
    jsonb_build_object(
      'role', v_user.role, 'role_keys', to_jsonb(v_roles), 'company_id', v_user.company_id,
      'is_active', v_user.is_active, 'invite_status', v_user.invite_status,
      'is_sales_executive', v_user.is_sales_executive, 'profile', v_profile
    ),
    jsonb_build_object('role', 'deactivated', 'is_active', false, 'deleted_at', coalesce(v_user.deleted_at, v_now)),
    v_reason, 'high'
  );

  RETURN jsonb_build_object(
    'user_id', p_user_id,
    'status', 'deactivated',
    'changed', true,
    'previous_role', v_user.role,
    'deactivated_at', coalesce(v_user.deleted_at, v_now)
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.set_staff_role_v1(
  p_user_id uuid,
  p_role text,
  p_is_sales_executive boolean DEFAULT NULL,
  p_commission_rate numeric DEFAULT NULL
)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid := auth.uid();
  v_actor_role text;
  v_role text := lower(nullif(btrim(p_role), ''));
  v_old public.users%ROWTYPE;
  v_new public.users%ROWTYPE;
  v_old_roles text[];
BEGIN
  IF v_actor IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'STAFF_ADMIN_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_user_id IS NULL OR v_role IS NULL THEN
    RAISE EXCEPTION 'USER_AND_ROLE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  IF p_user_id = v_actor THEN
    RAISE EXCEPTION 'CANNOT_CHANGE_OWN_ROLE' USING ERRCODE = '42501';
  END IF;
  IF p_commission_rate IS NOT NULL AND NOT (p_commission_rate >= 0 AND p_commission_rate <= 100) THEN
    RAISE EXCEPTION 'COMMISSION_RATE_OUT_OF_RANGE' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.staff_provisionable_roles s WHERE s.role_key = v_role AND s.is_active
  ) THEN
    RAISE EXCEPTION 'ROLE_NOT_PROVISIONABLE' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_old FROM public.users WHERE id = p_user_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'USER_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;
  IF v_old.is_active IS FALSE OR v_old.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION 'TARGET_IS_DEACTIVATED' USING ERRCODE = '22023';
  END IF;

  SELECT coalesce(array_agg(r.role_key), ARRAY[]::text[]) INTO v_old_roles
  FROM public.user_role_map m JOIN public.roles r ON r.id = m.role_id
  WHERE m.user_id = p_user_id;

  -- Buyer and pending accounts are never promoted through this path.
  IF NOT (
    public.is_staff_role(v_old.role)
    OR EXISTS (SELECT 1 FROM public.staff_provisionable_roles s WHERE s.role_key = lower(v_old.role))
  ) THEN
    RAISE EXCEPTION 'TARGET_IS_NOT_STAFF' USING ERRCODE = '22023';
  END IF;

  SELECT upper(role) INTO v_actor_role FROM public.users WHERE id = v_actor;
  IF v_actor_role <> 'SUPER_ADMIN' AND (
       v_role IN ('super_admin', 'owner', 'admin')
       OR lower(v_old.role) IN ('super_admin', 'owner', 'admin')
       OR v_old_roles && ARRAY['super_admin', 'owner', 'admin']
     ) THEN
    RAISE EXCEPTION 'SUPER_ADMIN_REQUIRED_FOR_PRIVILEGED_ROLE' USING ERRCODE = '42501';
  END IF;

  UPDATE public.users
  SET role = v_role,
      is_sales_executive = coalesce(p_is_sales_executive, is_sales_executive),
      commission_rate_percentage = coalesce(p_commission_rate, commission_rate_percentage)
  WHERE id = p_user_id
  RETURNING * INTO v_new;

  DELETE FROM public.user_role_map WHERE user_id = p_user_id;
  -- public.roles only registers some keys; other roles resolve from users.role.
  INSERT INTO public.user_role_map (user_id, role_id)
  SELECT p_user_id, r.id FROM public.roles r
  WHERE r.role_key = v_role AND r.is_active
  LIMIT 1;

  UPDATE public.profiles SET role = v_role WHERE id = p_user_id;

  INSERT INTO public.audit_logs
    (actor_id, module_name, entity_name, entity_id, action_type, old_value, new_value, risk_level)
  VALUES (
    v_actor, 'UserAdmin', 'users', p_user_id::text, 'STAFF_ROLE_SET',
    jsonb_build_object(
      'role', v_old.role, 'role_keys', to_jsonb(v_old_roles),
      'is_sales_executive', v_old.is_sales_executive,
      'commission_rate', v_old.commission_rate_percentage
    ),
    jsonb_build_object(
      'role', v_new.role,
      'is_sales_executive', v_new.is_sales_executive,
      'commission_rate', v_new.commission_rate_percentage
    ),
    'high'
  );

  RETURN jsonb_build_object(
    'user_id', p_user_id,
    'role', v_new.role,
    'is_sales_executive', v_new.is_sales_executive,
    'commission_rate', v_new.commission_rate_percentage
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.deactivate_staff_v1(uuid, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.set_staff_role_v1(uuid, text, boolean, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.deactivate_staff_v1(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.set_staff_role_v1(uuid, text, boolean, numeric) TO authenticated;

-- ---------------------------------------------------------------------------
-- Re-provisioning is the inverse of deactivation: clear deleted_at and the ban,
-- otherwise a re-hired user stays locked out by the checks added above.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.grant_staff_role(p_auth_user_id uuid, p_email text, p_display_name text, p_role_key text, p_actor uuid, p_department text DEFAULT NULL::text, p_designation text DEFAULT NULL::text)
 RETURNS users
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_role_key text := lower(p_role_key);
  v_actor_role text;
  v_actor_active boolean;
  v_role_row public.staff_provisionable_roles%ROWTYPE;
  v_existing public.users%ROWTYPE;
  v_user public.users%ROWTYPE;
BEGIN
  IF p_auth_user_id IS NULL OR p_actor IS NULL OR nullif(btrim(p_email), '') IS NULL THEN
    RAISE EXCEPTION 'auth_user_id, actor and email are required';
  END IF;

  SELECT role, is_active INTO v_actor_role, v_actor_active
  FROM public.users
  WHERE id = p_actor;
  IF v_actor_role IS NULL OR v_actor_role NOT IN ('super_admin', 'admin') OR v_actor_active IS NOT TRUE THEN
    RAISE EXCEPTION 'Not authorised to grant staff roles' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_role_row
  FROM public.staff_provisionable_roles
  WHERE role_key = v_role_key AND is_active;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Role % is not on the provisionable allowlist', v_role_key USING ERRCODE = '42501';
  END IF;

  IF v_actor_role = 'admin' AND v_role_key IN ('super_admin', 'owner', 'admin') THEN
    RAISE EXCEPTION 'Admin cannot grant privileged role %', v_role_key USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_existing FROM public.users WHERE id = p_auth_user_id;
  IF FOUND
     AND v_existing.role = v_role_key
     AND v_existing.is_active
     AND v_existing.deleted_at IS NULL
     AND v_existing.invite_status = 'active'
     AND v_existing.email IS NOT DISTINCT FROM btrim(p_email)
     AND v_existing.full_name IS NOT DISTINCT FROM coalesce(p_display_name, v_existing.full_name)
     AND v_existing.department IS NOT DISTINCT FROM coalesce(p_department, v_existing.department)
     AND v_existing.designation IS NOT DISTINCT FROM coalesce(p_designation, v_existing.designation)
  THEN
    RETURN v_existing;
  END IF;

  INSERT INTO public.users (id, email, full_name, role, department, designation, is_active, invite_status)
  VALUES (p_auth_user_id, btrim(p_email), p_display_name, v_role_key, p_department, p_designation, true, 'active')
  ON CONFLICT (id) DO UPDATE SET
    email = excluded.email,
    full_name = coalesce(excluded.full_name, public.users.full_name),
    role = excluded.role,
    department = coalesce(excluded.department, public.users.department),
    designation = coalesce(excluded.designation, public.users.designation),
    is_active = true,
    invite_status = 'active',
    deleted_at = NULL
  RETURNING * INTO v_user;

  -- Inverse of the sign-in ban applied by deactivate_staff_v1.
  UPDATE auth.users SET banned_until = NULL WHERE id = p_auth_user_id AND banned_until IS NOT NULL;
  -- Restores the deactivated profile; enforce_profile_approval_for_staff re-approves it.
  UPDATE public.profiles SET role = v_role_key WHERE id = p_auth_user_id AND role = 'DEACTIVATED';

  DELETE FROM public.user_role_map WHERE user_id = p_auth_user_id;
  INSERT INTO public.user_role_map (user_id, role_id)
  SELECT p_auth_user_id, r.id
  FROM public.roles r
  WHERE r.role_key = v_role_key AND r.is_active
  LIMIT 1;

  INSERT INTO public.audit_logs (actor_id, module_name, entity_name, entity_id, action_type, new_value, risk_level)
  VALUES (
    p_actor, 'UserAdmin', 'users', p_auth_user_id::text, 'STAFF_ROLE_GRANTED',
    jsonb_build_object('role', v_role_key, 'email', v_user.email, 'requires_step_up', v_role_row.requires_step_up),
    CASE WHEN v_role_row.requires_step_up THEN 'high' ELSE 'normal' END
  );

  RETURN v_user;
END;
$function$;

COMMIT;
