-- Core security hardening v1 (additive, signature-preserving; no data writes).
--
-- 1. Deactivated / soft-deleted staff no longer inherit privileged roles. Deactivation
--    (revoke_staff_user) flips users.is_active but leaves user_role_map and users.role in
--    place, and get_user_role / get_my_role_keys / is_team_member ignored is_active. Every
--    gate built on them (alias governance, WhatsApp knowledge submit/review, operator
--    decisions, Trace reprint approval) therefore kept admitting a revoked account.
--    Only an explicitly inactive (is_active = false) or deleted users row is affected;
--    non-privileged keys (buyer / pending) are still returned so onboarding is unchanged.
-- 2. resolve_dead_letter_v1: the role check compared get_user_role() (always upper-case)
--    against lower-case literals, so no authenticated admin could ever pass, and
--    `auth.role() <> 'service_role'` evaluates to NULL (check skipped) when no role claim exists.
--    The check is now upper-case, fail-closed and active-staff aware.
-- 3. Unauthenticated writers get input bounds: submit_b2b_access_request_v2 (field lengths) and
--    connect_record_delivery_v1 (p_error_category / p_resource length).
-- 4. log_cart_failure (any authenticated caller) now requires auth.uid() and bounds what it stores.
-- 5. The 20 older SECURITY DEFINER writers pinned to `search_path = public` get `public, pg_temp`.

-- Non-privileged role keys that an inactive account may keep (onboarding / buyer identity).
create or replace function public.is_non_privileged_role_key_v1(p_role_key text)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select upper(coalesce(p_role_key, '')) = any (array[
    'PENDING', 'BUYER', 'B2B_BUYER', 'CUSTOMER_USER', 'CLIENT', 'SPECIAL_BUYER', 'WHOLESALE_BUYER'
  ]);
$$;
revoke all on function public.is_non_privileged_role_key_v1(text) from public, anon, authenticated;
grant execute on function public.is_non_privileged_role_key_v1(text) to service_role;

create or replace function public.get_user_role(_user_id uuid)
returns text
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  with resolved as (
    select coalesce(
      (
        select upper(r.role_key)
        from public.user_role_map urm
        join public.roles r on r.id = urm.role_id
        where urm.user_id = _user_id
        order by
          case upper(r.role_key)
            when 'SUPER_ADMIN' then 1
            when 'ADMIN' then 2
            when 'FINANCE_HEAD' then 3
            when 'OPERATIONS_MANAGER' then 4
            when 'PRODUCTION_MANAGER' then 5
            when 'FINANCE_EXEC' then 6
            when 'DISPATCH_MANAGER' then 7
            when 'STORE_INCHARGE' then 8
            when 'SUPPORT_EXECUTIVE' then 9
            when 'SALES_EXECUTIVE' then 10
            else 99
          end
        limit 1
      ),
      (select upper(role) from public.users where id = _user_id limit 1)
    ) as role_key
  )
  select case
    when resolved.role_key is null then null
    when exists (
      select 1 from public.users u
      where u.id = _user_id and (u.is_active is false or u.deleted_at is not null)
    ) and not public.is_non_privileged_role_key_v1(resolved.role_key) then null
    else resolved.role_key
  end
  from resolved;
$$;

create or replace function public.is_team_member(_user_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1
    from public.user_role_map urm
    join public.roles r on r.id = urm.role_id
    where urm.user_id = _user_id
      and coalesce(r.is_active, true)
      and r.role_key in (
        'super_admin', 'admin', 'owner', 'catalogue_admin', 'catalogue_manager', 'operations', 'sales'
      )
  )
  and not exists (
    select 1 from public.users u
    where u.id = _user_id and (u.is_active is false or u.deleted_at is not null)
  );
$$;

create or replace function public.get_my_role_keys()
returns text[]
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  with caller as (
    select exists (
      select 1 from public.users u
      where u.id = auth.uid() and (u.is_active is false or u.deleted_at is not null)
    ) as inactive
  ),
  role_keys as (
    select lower(r.role_key) as role_key
    from public.user_role_map urm
    join public.roles r on r.id = urm.role_id
    where urm.user_id = auth.uid()
      and coalesce(r.is_active, true) = true

    union

    select lower(u.role) as role_key
    from public.users u
    where u.id = auth.uid()
      and u.role is not null

    union

    select lower(p.role) as role_key
    from public.profiles p
    where p.id = auth.uid()
      and p.role is not null
  )
  select coalesce(array_agg(distinct role_keys.role_key), array[]::text[])
  from role_keys
  cross join caller
  where role_keys.role_key is not null
    and (not caller.inactive or public.is_non_privileged_role_key_v1(role_keys.role_key));
$$;

create or replace function public.resolve_dead_letter_v1(
  p_dead_letter_id uuid,
  p_status text,
  p_resolution_note text default null
)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if auth.role() is distinct from 'service_role' then
    if auth.uid() is null or coalesce(public.get_user_role(auth.uid()), '') not in ('ADMIN', 'SUPER_ADMIN') then
      raise exception 'administrator or service role required' using errcode = '42501';
    end if;
  end if;

  if p_status not in ('requeued','resolved','discarded') then
    raise exception 'invalid terminal dead-letter status';
  end if;

  update public.dead_letter_entries
  set status = p_status,
      requeued_at = case when p_status = 'requeued' then now() else requeued_at end,
      resolved_at = case when p_status in ('resolved','discarded') then now() else resolved_at end,
      resolved_by = auth.uid(),
      resolution_note = p_resolution_note,
      updated_at = now()
  where id = p_dead_letter_id and status = 'open';

  if not found then
    raise exception 'open dead-letter entry not found';
  end if;
end;
$$;

create or replace function public.log_cart_failure(
  _company_id uuid,
  _error_message text,
  _error_code text default null,
  _context jsonb default '{}'::jsonb
)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if auth.uid() is null then
    raise exception 'authentication required' using errcode = '42501';
  end if;

  insert into public.audit_logs (
    actor_id, module_name, action_type, entity_name, entity_id,
    reason, new_value, risk_level
  ) values (
    auth.uid(),
    'cart',
    'create_draft_order_failed',
    'orders',
    coalesce(_company_id::text, '(null)'),
    left(_error_message, 500),
    jsonb_build_object(
      'error_code', left(_error_code, 100),
      'context', case
        when octet_length(coalesce(_context, '{}'::jsonb)::text) > 4096
          then jsonb_build_object('truncated', true)
        else _context
      end
    ),
    'high'
  );
end;
$$;

create or replace function public.connect_record_delivery_v1(
  p_token text,
  p_idempotency_key text,
  p_resource text,
  p_response_fingerprint text,
  p_status text default 'success',
  p_error_category text default null
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
DECLARE
  v_auth record;
  v_key text := btrim(coalesce(p_idempotency_key, ''));
  v_status text := lower(btrim(coalesce(p_status, '')));
  v_fingerprint text;
  v_prior record;
  v_delivery_id uuid;
  v_result jsonb;
BEGIN
  IF v_key IS NULL OR length(v_key) < 8 OR length(v_key) > 128 THEN
    RAISE EXCEPTION 'CONNECT_IDEMPOTENCY_INVALID' USING ERRCODE = '22023';
  END IF;
  IF v_status NOT IN ('success', 'failure') THEN
    RAISE EXCEPTION 'CONNECT_STATUS_INVALID' USING ERRCODE = '22023';
  END IF;
  IF octet_length(coalesce(p_response_fingerprint, '')) > 512
     OR octet_length(coalesce(p_error_category, '')) > 128
     OR octet_length(coalesce(p_resource, '')) > 128 THEN
    RAISE EXCEPTION 'CONNECT_PAYLOAD_TOO_LARGE' USING ERRCODE = '22023';
  END IF;

  SELECT *
    INTO v_auth
    FROM public.connect_internal_resolve_authorization_v1(p_token, p_resource, true);

  v_fingerprint := encode(
    extensions.digest(
      jsonb_build_object(
        'consumer_id', v_auth.consumer_id,
        'profile_id', v_auth.profile_id,
        'resource', btrim(p_resource),
        'response_fingerprint', coalesce(p_response_fingerprint, ''),
        'status', v_status,
        'error_category', coalesce(p_error_category, '')
      )::text,
      'sha256'
    ),
    'hex'
  );

  PERFORM pg_advisory_xact_lock(
    hashtextextended(v_auth.consumer_id::text || ':' || v_key, 0)
  );

  SELECT id, request_fingerprint, status, response_fingerprint
    INTO v_prior
    FROM public.connect_delivery_log
   WHERE consumer_id = v_auth.consumer_id
     AND idempotency_key = v_key;

  IF FOUND THEN
    IF v_prior.request_fingerprint <> v_fingerprint THEN
      RAISE EXCEPTION 'CONNECT_IDEMPOTENCY_CONFLICT' USING ERRCODE = 'P0001';
    END IF;
    RETURN jsonb_build_object(
      'delivery_id', v_prior.id,
      'consumer_id', v_auth.consumer_id,
      'resource', p_resource,
      'status', v_prior.status,
      'idempotency_replayed', true
    );
  END IF;

  INSERT INTO public.connect_delivery_log (
    consumer_id,
    profile_id,
    resource,
    idempotency_key,
    request_fingerprint,
    response_fingerprint,
    status,
    error_category,
    correlation_id
  ) VALUES (
    v_auth.consumer_id,
    v_auth.profile_id,
    btrim(p_resource),
    v_key,
    v_fingerprint,
    nullif(btrim(coalesce(p_response_fingerprint, '')), ''),
    v_status,
    nullif(btrim(coalesce(p_error_category, '')), ''),
    v_key
  )
  RETURNING id INTO v_delivery_id;

  v_result := jsonb_build_object(
    'delivery_id', v_delivery_id,
    'consumer_id', v_auth.consumer_id,
    'resource', p_resource,
    'status', v_status,
    'idempotency_replayed', false
  );

  RETURN v_result;
END;
$$;

create or replace function public.submit_b2b_access_request_v2(
  p_business_name text,
  p_contact_name text,
  p_contact_email text,
  p_contact_phone text,
  p_gst_number text default null,
  p_registered_address text default null,
  p_preferred_dispatch text default null,
  p_preferred_dispatch_other_name text default null,
  p_trade_declaration boolean default false,
  p_data_consent boolean default false
)
returns table(application_id uuid, application_status text, duplicate boolean)
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_email text := lower(btrim(coalesce(p_contact_email, '')));
  v_mobile text := public.normalize_b2b_access_mobile_v2(coalesce(p_contact_phone, ''));
  v_existing public.b2b_applications%rowtype;
  v_app_id uuid;
begin
  -- Bounds first: this RPC is callable without a session, so reject oversized input before any work.
  if length(coalesce(p_business_name, '')) > 200
     or length(coalesce(p_contact_name, '')) > 120
     or length(coalesce(p_contact_email, '')) > 254
     or length(coalesce(p_contact_phone, '')) > 32
     or length(coalesce(p_gst_number, '')) > 32
     or length(coalesce(p_registered_address, '')) > 1000
     or length(coalesce(p_preferred_dispatch, '')) > 100
     or length(coalesce(p_preferred_dispatch_other_name, '')) > 200 then
    raise exception 'VALIDATION_FAILED: input exceeds the permitted length' using errcode = '22023';
  end if;

  if coalesce(btrim(p_business_name), '') = '' then
    raise exception 'VALIDATION_FAILED: business_name is required' using errcode = '22023';
  end if;
  if coalesce(btrim(p_contact_name), '') = '' then
    raise exception 'VALIDATION_FAILED: contact_name is required' using errcode = '22023';
  end if;
  if v_email = '' or position('@' in v_email) <= 1 then
    raise exception 'VALIDATION_FAILED: valid contact_email is required' using errcode = '22023';
  end if;
  if v_mobile is null or length(v_mobile) < 10 or length(v_mobile) > 15 then
    raise exception 'VALIDATION_FAILED: valid contact_phone is required' using errcode = '22023';
  end if;
  if not coalesce(p_trade_declaration, false) or not coalesce(p_data_consent, false) then
    raise exception 'VALIDATION_FAILED: trade_declaration and data_consent must both be accepted'
      using errcode = '22023';
  end if;

  select *
    into v_existing
  from public.b2b_applications a
  where lower(btrim(coalesce(a.contact_email, ''))) = v_email
    and public.normalize_b2b_access_mobile_v2(coalesce(a.mobile_number, a.contact_phone, '')) = v_mobile
  order by a.created_at desc nulls last
  limit 1;

  if found then
    return query select v_existing.id, v_existing.status, true;
    return;
  end if;

  begin
    insert into public.b2b_applications (
      business_name,
      contact_name,
      contact_person,
      contact_email,
      contact_phone,
      mobile_number,
      gst_number,
      registered_address,
      preferred_dispatch,
      preferred_dispatch_other_name,
      trade_declaration,
      data_consent,
      user_id,
      resolved_company_id,
      status
    ) values (
      btrim(p_business_name),
      btrim(p_contact_name),
      btrim(p_contact_name),
      v_email,
      btrim(p_contact_phone),
      v_mobile,
      nullif(btrim(p_gst_number), ''),
      nullif(btrim(p_registered_address), ''),
      nullif(btrim(p_preferred_dispatch), ''),
      case
        when upper(coalesce(btrim(p_preferred_dispatch), '')) = 'OTHER'
          then nullif(btrim(p_preferred_dispatch_other_name), '')
        else null
      end,
      true,
      true,
      null,
      null,
      'pending'
    )
    returning id into v_app_id;
  exception when unique_violation then
    select *
      into v_existing
    from public.b2b_applications a
    where lower(btrim(coalesce(a.contact_email, ''))) = v_email
      and public.normalize_b2b_access_mobile_v2(coalesce(a.mobile_number, a.contact_phone, '')) = v_mobile
    order by a.created_at desc nulls last
    limit 1;

    if found then
      return query select v_existing.id, v_existing.status, true;
      return;
    end if;
    raise;
  end;

  return query select v_app_id, 'pending'::text, false;
end;
$$;

-- search_path hygiene for the 20 older SECURITY DEFINER writers pinned to `search_path = public`.
-- `public` alone leaves pg_temp implicitly FIRST for relation lookups; naming it last removes the
-- temp-schema shadowing window. Signatures, bodies and grants are untouched.
do $$
declare
  r record;
begin
  for r in
    select p.oid::regprocedure as sig
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.prosecdef
      and p.proconfig = array['search_path=public']
      and p.proname = any (array[
        'activate_company_on_application_approval',
        'approve_b2b_access_request_v2',
        'approve_b2b_trade_application_v1',
        'create_sales_order_draft_atomic',
        'handle_credit_payment',
        'handle_new_user',
        'ingest_whatsapp_inbound_message',
        'link_buyer_on_application_approval',
        'notify_admin_new_b2b_application',
        'record_whatsapp_operator_decision',
        'reject_b2b_trade_application_v1',
        'reject_sales_order_draft_atomic',
        'run_month_end_credit_lock',
        'submit_b2b_trade_application_v1',
        'submit_sales_order_draft_for_review_atomic',
        'transition_sales_order_draft_status',
        'update_outstanding_on_order',
        'update_sales_order_draft_operator_final'
      ])
  loop
    execute format('alter function %s set search_path = public, pg_temp', r.sig);
  end loop;
end;
$$;
