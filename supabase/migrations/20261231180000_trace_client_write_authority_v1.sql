-- Trace client writes through governed functions.
-- Signed-in users hold no insert or update on ols_* tables, so carton creation, label print records,
-- scan history, reprint requests, label templates and audit entries were all refused. Each function
-- below checks the caller's role, takes only the columns the client may set, and stamps the actor
-- from the session. No table grant changes.

create or replace function public.trace_assert_any_role_v1(p_actions text[])
returns void language plpgsql stable set search_path to 'public', 'pg_temp' as $$
begin
  if auth.uid() is null then
    raise exception 'NOT_AUTHENTICATED' using errcode = 'P0001';
  end if;
  if public.account_is_deactivated_v1()
     or not exists (select 1 from unnest(p_actions) a where public.trace_role_allowed_v1(a)) then
    raise exception 'NOT_AUTHORIZED: Trace % authority required', array_to_string(p_actions, ' or ')
      using errcode = 'P0001';
  end if;
end $$;

create or replace function public.trace_create_carton_v1(p_row jsonb)
returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare v public.ols_cartons;
begin
  perform public.trace_assert_any_role_v1(array['packing']);
  if nullif(btrim(p_row->>'carton_no'), '') is null or nullif(btrim(p_row->>'order_ref'), '') is null then
    raise exception 'TRACE_CARTON_INVALID' using errcode = '22023';
  end if;
  insert into public.ols_cartons(carton_no, order_ref, customer_code, customer_name, carton_index, status, metadata)
  values (btrim(p_row->>'carton_no'), btrim(p_row->>'order_ref'), p_row->>'customer_code',
          p_row->>'customer_name', (p_row->>'carton_index')::integer, 'draft',
          coalesce(p_row->'metadata', '{}'::jsonb))
  returning * into v;
  return to_jsonb(v);
end $$;

create or replace function public.trace_record_print_job_v1(p_row jsonb)
returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare v public.ols_print_jobs;
begin
  perform public.trace_assert_any_role_v1(array['production', 'packing', 'dispatch', 'finance']);
  if nullif(p_row->>'command_payload', '') is null or p_row->>'command_lang' is null
     or p_row->>'command_lang' not in ('TSPL', 'ZPL') then
    raise exception 'TRACE_PRINT_JOB_INVALID' using errcode = '22023';
  end if;
  -- A print job records a generated command, never a confirmed physical print.
  insert into public.ols_print_jobs(template_id, printer_id, command_lang, command_payload, status, created_by)
  values ((p_row->>'template_id')::uuid, (p_row->>'printer_id')::uuid, p_row->>'command_lang',
          p_row->>'command_payload', 'generated', auth.uid())
  returning * into v;
  return to_jsonb(v);
end $$;

create or replace function public.trace_record_print_log_v1(p_row jsonb)
returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare v public.ols_print_logs;
begin
  perform public.trace_assert_any_role_v1(array['production', 'packing', 'dispatch', 'finance']);
  if nullif(p_row->>'ref_type', '') is null or p_row->>'ref_id' is null then
    raise exception 'TRACE_PRINT_LOG_INVALID' using errcode = '22023';
  end if;
  -- Reprints are recorded only by trace_record_reprint_command_v1, which enforces approval.
  if coalesce((p_row->>'is_reprint')::boolean, false) then
    raise exception 'TRACE_REPRINT_COMMAND_REQUIRED' using errcode = '22023';
  end if;
  insert into public.ols_print_logs(ref_type, ref_id, printer_id, printed_by, is_reprint, reprint_count, reason, success)
  values (p_row->>'ref_type', (p_row->>'ref_id')::uuid, (p_row->>'printer_id')::uuid, auth.uid(), false, 0,
          p_row->>'reason', coalesce((p_row->>'success')::boolean, true))
  returning * into v;
  return to_jsonb(v);
end $$;

create or replace function public.trace_record_scan_v1(p_row jsonb)
returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare v public.ols_scan_history;
begin
  perform public.trace_assert_any_role_v1(array['production', 'packing', 'dispatch', 'finance', 'gate']);
  if nullif(p_row->>'scan_value', '') is null or nullif(p_row->>'scan_context', '') is null
     or p_row->>'result' is null or p_row->>'result' not in ('green', 'red') then
    raise exception 'TRACE_SCAN_INVALID' using errcode = '22023';
  end if;
  insert into public.ols_scan_history(id, scan_value, scan_context, user_id, result, metadata)
  values (coalesce((p_row->>'id')::uuid, gen_random_uuid()), p_row->>'scan_value', p_row->>'scan_context',
          auth.uid(), p_row->>'result', coalesce(p_row->'metadata', '{}'::jsonb))
  returning * into v;
  return to_jsonb(v);
end $$;

create or replace function public.trace_update_scan_sync_v1(p_scan_history_id uuid, p_patch jsonb)
returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare v public.ols_scan_history;
begin
  perform public.trace_assert_any_role_v1(array['production', 'packing', 'dispatch', 'finance', 'gate']);
  -- Only the client's own sync notes. The scanned value, result and scan evidence stay as recorded.
  update public.ols_scan_history h
     set metadata = coalesce(h.metadata, '{}'::jsonb) || coalesce((
           select jsonb_object_agg(e.key, e.value) from jsonb_each(p_patch) e
            where e.key in ('central_sync_status', 'central_failure_reason', 'central_reference',
                            'central_submitted_at', 'central_readback_status')), '{}'::jsonb)
   where h.id = p_scan_history_id and h.user_id = auth.uid()
  returning * into v;
  if v.id is null then
    raise exception 'TRACE_SCAN_NOT_FOUND' using errcode = 'P0001';
  end if;
  return to_jsonb(v);
end $$;

create or replace function public.trace_create_reprint_request_v1(p_row jsonb)
returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare v public.ols_reprint_requests;
begin
  perform public.trace_assert_any_role_v1(array['production', 'packing', 'dispatch']);
  if nullif(p_row->>'ref_type', '') is null or p_row->>'ref_id' is null
     or nullif(btrim(p_row->>'reason'), '') is null then
    raise exception 'TRACE_REPRINT_REQUEST_INVALID' using errcode = '22023';
  end if;
  insert into public.ols_reprint_requests(ref_type, ref_id, reason, status, requested_by)
  values (p_row->>'ref_type', (p_row->>'ref_id')::uuid, p_row->>'reason', 'pending', auth.uid())
  returning * into v;
  return to_jsonb(v);
end $$;

create or replace function public.trace_reject_reprint_request_v1(p_request_id uuid, p_reason text)
returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare v public.ols_reprint_requests;
begin
  if not public.trace_reprint_approver_allowed_v1() then
    raise exception 'NOT_AUTHORIZED: Trace reprint approval authority required' using errcode = 'P0001';
  end if;
  update public.ols_reprint_requests
     set status = 'rejected', reason = coalesce(nullif(btrim(p_reason), ''), reason)
   where id = p_request_id and status = 'pending'
  returning * into v;
  if v.id is null then
    raise exception 'TRACE_REPRINT_REQUEST_NOT_PENDING' using errcode = 'P0001';
  end if;
  insert into public.ols_audit_logs(action, entity_type, entity_id, user_id, details)
  values ('trace_reprint_request_rejected', 'reprint_request', v.id, auth.uid(),
          jsonb_build_object('ref_type', v.ref_type, 'ref_id', v.ref_id));
  return to_jsonb(v);
end $$;

create or replace function public.trace_save_label_template_v1(p_row jsonb)
returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare v public.ols_label_templates;
begin
  if auth.uid() is null or public.account_is_deactivated_v1() or not exists (
       select 1 from unnest(public.get_current_user_roles()) r
        where upper(r) in ('OPERATIONS_MANAGER', 'ADMIN', 'SUPER_ADMIN', 'OWNER')) then
    raise exception 'NOT_AUTHORIZED: label template authority required' using errcode = 'P0001';
  end if;
  if nullif(btrim(p_row->>'name'), '') is null then
    raise exception 'TRACE_LABEL_TEMPLATE_INVALID' using errcode = '22023';
  end if;
  insert into public.ols_label_templates(name, label_type, width_mm, height_mm, barcode_type, show_qr, font_scale, fields)
  values (btrim(p_row->>'name'), p_row->>'label_type', (p_row->>'width_mm')::numeric, (p_row->>'height_mm')::numeric,
          p_row->>'barcode_type', (p_row->>'show_qr')::boolean, (p_row->>'font_scale')::numeric, p_row->'fields')
  returning * into v;
  return to_jsonb(v);
end $$;

create or replace function public.trace_record_audit_v1(p_row jsonb)
returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare v public.ols_audit_logs;
begin
  perform public.trace_assert_any_role_v1(array['production', 'packing', 'dispatch', 'finance', 'gate']);
  -- 'trace_' actions are written only by the functions that performed them; no idempotency key is
  -- accepted, so a client entry can never stand in for one of theirs.
  if nullif(p_row->>'action', '') is null or lower(p_row->>'action') like 'trace\_%'
     or nullif(p_row->>'entity_type', '') is null then
    raise exception 'TRACE_AUDIT_INVALID' using errcode = '22023';
  end if;
  insert into public.ols_audit_logs(action, entity_type, entity_id, user_id, details)
  values (p_row->>'action', p_row->>'entity_type',
          case when p_row->>'entity_id' ~ '^[0-9a-fA-F-]{36}$' then (p_row->>'entity_id')::uuid end,
          auth.uid(),
          coalesce(p_row->'details', '{}'::jsonb) - 'handover_evidence' - 'idempotency_key')
  returning * into v;
  return to_jsonb(v);
end $$;

do $$
declare f text;
begin
  foreach f in array array[
    'trace_assert_any_role_v1(text[])', 'trace_create_carton_v1(jsonb)', 'trace_record_print_job_v1(jsonb)',
    'trace_record_print_log_v1(jsonb)', 'trace_record_scan_v1(jsonb)', 'trace_update_scan_sync_v1(uuid,jsonb)',
    'trace_create_reprint_request_v1(jsonb)', 'trace_reject_reprint_request_v1(uuid,text)',
    'trace_save_label_template_v1(jsonb)', 'trace_record_audit_v1(jsonb)'
  ] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated, service_role', f);
  end loop;
end $$;

-- Gate staff scan and keep an audit trail but take no part in the other Trace actions.
create or replace function public.trace_role_allowed_v1(p_action text)
returns boolean language sql stable set search_path to 'public', 'pg_temp' as $$
  with roles as (select upper(x) role from unnest(public.get_current_user_roles()) x)
  select auth.uid() is not null and case p_action
    when 'production' then exists(select 1 from roles where role in ('PRODUCTION','PRODUCTION_HEAD','PRODUCTION_MANAGER','OPERATIONS_MANAGER','ADMIN','SUPER_ADMIN','OWNER'))
    when 'packing' then exists(select 1 from roles where role in ('PACKING','PACKING_SUPERVISOR','ASSEMBLY_SUPERVISOR','ASSEMBLY_HEAD','OPERATIONS_MANAGER','ADMIN','SUPER_ADMIN','OWNER'))
    when 'dispatch' then exists(select 1 from roles where role in ('DISPATCH','DISPATCH_HEAD','DISPATCH_MANAGER','DISPATCH_INCHARGE','OPERATIONS_MANAGER','ADMIN','SUPER_ADMIN','OWNER'))
    when 'finance' then exists(select 1 from roles where role in ('FINANCE','FINANCE_HEAD','FINANCE_EXEC','ADMIN','SUPER_ADMIN','OWNER'))
    when 'gate' then exists(select 1 from roles where role in ('SECURITY_CONTROL','GATE_SECURITY','ADMIN','SUPER_ADMIN','OWNER'))
    else false end
$$;

-- Trace picks products and orders from its own lists, which held only the May sample rows.
-- Copies active sellable products and orders that can still be packed or dispatched.
create or replace function public.trace_refresh_reference_cache_v1()
returns jsonb language plpgsql security definer set search_path to 'public', 'pg_temp' as $$
declare v_products integer; v_orders integer;
begin
  if auth.uid() is null or public.account_is_deactivated_v1() or not public.is_internal_staff(auth.uid()) then
    raise exception 'TRACE_REFERENCE_AUTHORITY_REQUIRED' using errcode = '42501';
  end if;

  insert into public.ols_products_cache as c (external_ref, sku, name, category, default_net_weight, default_gross_weight, shelf_life_days)
  select distinct on (p.sku) p.id::text, p.sku, coalesce(nullif(btrim(p.product_name), ''), p.name), p.category,
         p.net_weight_grams / 1000.0, p.gross_weight_grams / 1000.0, p.shelf_life_days
    from public.products p
   where p.is_active and p.usage_scope = 'sellable' and nullif(btrim(p.sku), '') is not null and p.sku not like 'DRAFT-%'
     and coalesce(nullif(btrim(p.product_name), ''), nullif(btrim(p.name), '')) is not null
   order by p.sku, p.id
  on conflict (sku) do update
    set external_ref = excluded.external_ref, name = excluded.name, category = excluded.category,
        default_net_weight = excluded.default_net_weight, default_gross_weight = excluded.default_gross_weight,
        shelf_life_days = excluded.shelf_life_days
    where (c.external_ref, c.name, c.category, c.default_net_weight, c.default_gross_weight, c.shelf_life_days)
          is distinct from (excluded.external_ref, excluded.name, excluded.category, excluded.default_net_weight,
                            excluded.default_gross_weight, excluded.shelf_life_days);
  get diagnostics v_products = row_count;

  insert into public.ols_orders_cache as c (external_ref, order_number, customer_name, destination, status)
  select o.id::text, o.order_number, co.business_name, co.registered_address,
         case when o.status::text in ('dispatched', 'delivered', 'cancelled', 'draft') then 'closed' else 'open' end
    from public.orders o
    left join public.companies co on co.id = o.company_id
   where nullif(btrim(o.order_number), '') is not null
     and (o.status::text not in ('dispatched', 'delivered', 'cancelled', 'draft')
          or exists (select 1 from public.ols_orders_cache x where x.order_number = o.order_number))
  on conflict (order_number) do update
    set external_ref = excluded.external_ref, customer_name = excluded.customer_name,
        destination = excluded.destination, status = excluded.status
    where (c.external_ref, c.customer_name, c.destination, c.status)
          is distinct from (excluded.external_ref, excluded.customer_name, excluded.destination, excluded.status);
  get diagnostics v_orders = row_count;

  return jsonb_build_object('products', v_products, 'orders', v_orders);
end $$;

revoke all on function public.trace_refresh_reference_cache_v1() from public, anon;
grant execute on function public.trace_refresh_reference_cache_v1() to authenticated, service_role;
