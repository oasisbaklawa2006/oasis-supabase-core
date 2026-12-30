-- Staff invite, grant and revoke refused administrators whose public.users.role
-- is stored in capitals ('SUPER_ADMIN', 'ADMIN'): the three checks compared the
-- lowercase spelling only. Compare case-insensitively, as
-- 20261223100000 already does for the other staff policies. No data changes,
-- and CREATE OR REPLACE keeps the existing grants.

CREATE OR REPLACE FUNCTION public.can_grant_staff_role(p_actor uuid, p_role_key text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.users u
    JOIN public.staff_provisionable_roles r
      ON r.role_key = lower(p_role_key)
     AND r.is_active
    WHERE u.id = p_actor
      AND u.is_active IS TRUE
      AND (
        lower(u.role) = 'super_admin'
        OR (
          lower(u.role) = 'admin'
          AND r.role_key NOT IN ('super_admin', 'owner', 'admin')
        )
      )
  );
$$;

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
  v_unlinked uuid;
BEGIN
  IF p_auth_user_id IS NULL OR p_actor IS NULL OR nullif(btrim(p_email), '') IS NULL THEN
    RAISE EXCEPTION 'auth_user_id, actor and email are required';
  END IF;

  SELECT lower(role), is_active INTO v_actor_role, v_actor_active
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

  -- Retire staff records that hold this email but that nobody can sign in to.
  LOOP
    v_unlinked := public.unlinked_staff_record_id(p_email, p_auth_user_id);
    EXIT WHEN v_unlinked IS NULL;
    UPDATE public.users
      SET email = 'unlinked.' || v_unlinked::text || '@invalid.invalid', is_active = false,
          deleted_at = coalesce(deleted_at, now())
      WHERE id = v_unlinked;
    DELETE FROM public.user_role_map WHERE user_id = v_unlinked;
    INSERT INTO public.audit_logs (actor_id, module_name, entity_name, entity_id, action_type, new_value, risk_level)
    VALUES (p_actor, 'UserAdmin', 'users', v_unlinked::text, 'UNLINKED_STAFF_RECORD_RETIRED',
      jsonb_build_object('email', btrim(p_email), 'replaced_by', p_auth_user_id), 'normal');
  END LOOP;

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

CREATE OR REPLACE FUNCTION public.revoke_staff_user(p_target_user_id uuid, p_reason text)
RETURNS public.users
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := auth.uid();
  v_actor_role text;
  v_actor_active boolean;
  v_user public.users%ROWTYPE;
BEGIN
  SELECT lower(role), is_active INTO v_actor_role, v_actor_active
  FROM public.users
  WHERE id = v_actor;
  IF v_actor IS NULL OR v_actor_role IS NULL OR v_actor_role NOT IN ('super_admin', 'admin') OR v_actor_active IS NOT TRUE THEN
    RAISE EXCEPTION 'Not authorised to revoke staff users' USING ERRCODE = '42501';
  END IF;
  IF nullif(btrim(p_reason), '') IS NULL THEN
    RAISE EXCEPTION 'A revocation reason is required';
  END IF;

  SELECT * INTO v_user FROM public.users WHERE id = p_target_user_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'User not found';
  END IF;

  IF NOT v_user.is_active THEN
    RETURN v_user;
  END IF;

  PERFORM set_config('oasis.staff_authority', 'governed', true);
  UPDATE public.users
  SET is_active = false, invite_status = 'revoked'
  WHERE id = p_target_user_id
  RETURNING * INTO v_user;
  PERFORM set_config('oasis.staff_authority', '', true);

  INSERT INTO public.audit_logs (actor_id, module_name, entity_name, entity_id, action_type, reason, risk_level)
  VALUES (v_actor, 'UserAdmin', 'users', p_target_user_id::text, 'STAFF_USER_REVOKED', p_reason, 'high');

  RETURN v_user;
END;
$$;

REVOKE ALL ON FUNCTION public.can_grant_staff_role(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.can_grant_staff_role(uuid, text) TO service_role;
REVOKE ALL ON FUNCTION public.grant_staff_role(uuid, text, text, text, uuid, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.grant_staff_role(uuid, text, text, text, uuid, text, text) TO service_role;
REVOKE ALL ON FUNCTION public.revoke_staff_user(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.revoke_staff_user(uuid, text) TO authenticated;
