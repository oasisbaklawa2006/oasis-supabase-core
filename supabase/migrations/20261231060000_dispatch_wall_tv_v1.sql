-- A wall TV for Dispatch, and invitations for staff records that never had a sign-in.
--
-- 1. 'DISPATCH' becomes a TV group, read through dispatch_tv_board_v1(). The board carries no price,
--    value or payment field, so it can hang where anyone on the floor can read it.
-- 2. A public.users staff record without an auth.users identity held its email, so inviting that
--    person failed on the unique email. The invitation now retires the unlinked record.

set local lock_timeout = '5s';
set local statement_timeout = '60s';

create or replace function public.is_canonical_tv_group(p_group text)
returns boolean
language sql
immutable
set search_path to ''
as $function$
  select p_group = any (array[
    'BAKERY', 'CHOCOLATES_CONFECTIONERY', 'FUSION_SWEETS',
    'ARABIC_SWEETS', 'SEASONED_NUTS_MIXES', 'RGS', 'PACKING_ASSEMBLY', 'DISPATCH'
  ]);
$function$;

create function public.dispatch_tv_board_v1()
returns jsonb
language plpgsql
stable
security definer
set search_path to ''
as $function$
declare
  v_result jsonb;
begin
  if auth.uid() is null or not (
    coalesce(public.current_tv_group() = 'DISPATCH', false)
    or exists (select 1 from public.users u
      where u.id = auth.uid() and u.is_active is true and u.deleted_at is null
        and upper(btrim(u.role)) in ('SUPER_ADMIN', 'ADMIN', 'OPERATIONS_MANAGER',
          'DISPATCH_HEAD', 'DISPATCH_MANAGER', 'DISPATCH_INCHARGE'))
  ) then
    raise exception 'DISPATCH_TV_ROLE_REQUIRED' using errcode = '42501';
  end if;

  with waiting as (
    select o.id, o.order_number, o.status, o.company_id, o.created_at,
      o.tracking_number, o.courier_name,
      coalesce(o.admin_promised_date, o.requested_dispatch_date, o.system_estimated_date, o.estimated_despatch_date) as due_date
    from public.orders o
    where lower(o.status) in ('packed_ready', 'cleared_for_dispatch')
  ), shown as (
    select * from waiting order by due_date nulls last, created_at limit 60
  )
  select jsonb_build_object(
    'server_now', now(),
    'today', (now() at time zone 'Asia/Kolkata')::date,
    'total', (select count(*) from waiting),
    'late', (select count(*) from waiting where due_date < (now() at time zone 'Asia/Kolkata')::date),
    'due_today', (select count(*) from waiting where due_date = (now() at time zone 'Asia/Kolkata')::date),
    'cleared', (select count(*) from waiting where lower(status) = 'cleared_for_dispatch'),
    'orders', coalesce((select jsonb_agg(jsonb_build_object(
      'order_id', s.id,
      'order_number', s.order_number,
      'customer', c.business_name,
      'due_date', s.due_date,
      'cleared', lower(s.status) = 'cleared_for_dispatch',
      'cartons', greatest(
        (select count(*) from public.b2b_dispatch_cartons k
          join public.b2b_dispatch_consignments g on g.id = k.consignment_id where g.order_id = s.id),
        (select count(*) from public.dispatch_cartons d where d.order_id = s.id)),
      'items', (select count(*) from public.order_items i
        where i.order_id = s.id and public.packing_floor_is_wall_line(i.task_type, i.notes, i.quantity)),
      'courier', nullif(btrim(s.courier_name), ''),
      'tracking', nullif(btrim(s.tracking_number), ''),
      'instructions', (select n.instructions from public.order_dispatch_instructions n where n.order_id = s.id)
    ) order by s.due_date nulls last, s.created_at)
    from shown s left join public.companies c on c.id = s.company_id), '[]'::jsonb)
  ) into v_result;
  return v_result;
end;
$function$;

comment on function public.dispatch_tv_board_v1() is
  'Orders packed or cleared and waiting to leave, for the Dispatch wall. Read only; no commercial fields.';
revoke all on function public.dispatch_tv_board_v1() from public, anon, authenticated, service_role;
grant execute on function public.dispatch_tv_board_v1() to authenticated;

-- A staff record that no one can sign in to, holding this email.
create function public.unlinked_staff_record_id(p_email text, p_new_id uuid)
returns uuid
language sql
stable
security definer
set search_path to ''
as $function$
  select u.id from public.users u
  where lower(u.email) = lower(btrim(p_email))
    and u.id <> p_new_id
    and (public.is_staff_role(u.role) or lower(u.role) in ('tv_display', 'tv_assembly', 'tv_ready'))
    and not exists (select 1 from auth.users a where a.id = u.id);
$function$;
revoke all on function public.unlinked_staff_record_id(text, uuid) from public, anon, authenticated, service_role;

-- Creating the identity must not collide with that record. Retiring it is left to grant_staff_role,
-- which only an administrator can reach.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  v_provider text := lower(coalesce(new.raw_app_meta_data ->> 'provider', ''));
begin
  -- Direct SQL/system principals do not carry GoTrue provider metadata. Their
  -- owning governed routines must create public.users explicitly.
  if v_provider = '' then
    return new;
  end if;

  -- MSG91 is the canonical mobile authority. Its Edge function verifies the
  -- provider access token first and only then creates/binds public.users.
  if nullif(btrim(coalesce(new.phone, '')), '') is not null then
    return new;
  end if;

  if public.unlinked_staff_record_id(new.email, new.id) is not null then
    return new;
  end if;

  insert into public.users (
    id,
    email,
    role,
    is_active,
    invite_status
  )
  values (
    new.id,
    new.email,
    'PENDING',
    true,
    'pending'
  )
  on conflict (id) do nothing;

  return new;
end;
$function$;

-- Unchanged from the live definition except for the retire step.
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
