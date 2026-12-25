-- Order amendment, cancellation, substitution, priority and owner changes. Central has shown these buttons
-- without any Core function behind them. An order may only be changed or cancelled before the factory has it
-- and before money or an issued proforma is attached; anything later needs finance or operations first.

create table public.order_change_events (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders (id) on delete restrict,
  action text not null check (action in ('amend', 'cancel_request', 'cancel', 'substitute', 'priority', 'owner')),
  before_state jsonb not null,
  after_state jsonb not null,
  reason text not null check (length(btrim(reason)) between 3 and 1000),
  evidence_reference text,
  source_channel text not null default 'CENTRAL',
  source_reference text,
  correlation_id text not null,
  idempotency_key text not null unique,
  request_fingerprint text not null,
  actor_id uuid not null,
  actor_role text not null,
  created_at timestamptz not null default now()
);
create index order_change_events_order_idx on public.order_change_events (order_id, created_at desc);

create table public.order_owner_assignments (
  order_id uuid primary key references public.orders (id) on delete cascade,
  owner_user_id uuid not null references public.users (id) on delete restrict,
  assigned_by uuid not null,
  assigned_at timestamptz not null default now()
);

-- Cancelling takes two people: one asks, a different admin confirms.
create table public.order_cancellation_requests (
  order_id uuid primary key references public.orders (id) on delete cascade,
  requested_by uuid not null references public.users (id) on delete restrict,
  reason text not null,
  order_status text,
  commercial_version_id uuid,
  requested_at timestamptz not null default now()
);
alter table public.order_cancellation_requests enable row level security;
revoke all on public.order_cancellation_requests from public, anon, authenticated;

alter table public.order_change_events enable row level security;
alter table public.order_owner_assignments enable row level security;
revoke all on public.order_change_events, public.order_owner_assignments from public, anon, authenticated;
grant select on public.order_change_events, public.order_owner_assignments to authenticated;
-- The order's own policies decide which orders a person may see.
create policy order_change_events_staff_read on public.order_change_events for select to authenticated
  using (public.is_internal_staff(auth.uid()) and exists (select 1 from public.orders o where o.id = order_id));
create policy order_owner_assignments_staff_read on public.order_owner_assignments for select to authenticated
  using (public.is_internal_staff(auth.uid()) and exists (select 1 from public.orders o where o.id = order_id));

create or replace function public.prevent_order_change_event_mutation_v1()
returns trigger language plpgsql set search_path to ''
as $$ begin raise exception 'ORDER_CHANGE_EVENT_IMMUTABLE' using errcode = '42501'; end $$;
create trigger order_change_events_immutable before update or delete on public.order_change_events
  for each row execute function public.prevent_order_change_event_mutation_v1();

create or replace function public.order_change_actor_role_v1(p_action text)
returns text language plpgsql stable security definer set search_path to ''
as $$
declare v_role text := upper(coalesce(public.get_user_role(auth.uid()), ''));
begin
  if auth.uid() is null or not coalesce(public.is_internal_staff(auth.uid()), false)
     or v_role <> all (case p_action
       when 'amend' then array['ADMIN', 'SUPER_ADMIN', 'OPERATIONS_MANAGER', 'FINANCE_HEAD', 'SALES_EXECUTIVE']
       when 'substitute' then array['ADMIN', 'SUPER_ADMIN', 'OPERATIONS_MANAGER', 'FINANCE_HEAD', 'SALES_EXECUTIVE']
       else array['ADMIN', 'SUPER_ADMIN', 'OPERATIONS_MANAGER'] end) then
    raise exception 'ORDER_CHANGE_ROLE_REQUIRED' using errcode = '42501';
  end if;
  return v_role;
end $$;

-- Every reason the order cannot be changed, as codes and plain sentences. Empty means it can.
create or replace function public.order_change_blockers_v1(p_order_id uuid)
returns jsonb language sql stable security definer set search_path to ''
as $$
  with o as (select * from public.orders where id = p_order_id),
  b(code, message) as (
    select 'ORDER_IS_HISTORICAL', 'This order was imported from the old system and cannot be changed here.'
      from o where o.order_origin = 'LEGACY_ERP'
    union all select 'ORDER_STATUS_TOO_LATE', 'The order has moved past the point where it can be changed.'
      from o where lower(coalesce(o.status, '')) not in ('submitted', 'confirmed', 'approved', 'awaiting_advance', 'awaiting_payment')
    union all select 'ORDER_IN_FACTORY', 'The factory or dispatch team has already started on this order.'
      from o where exists (select 1 from public.b2b_assembly_jobs j where j.order_id = o.id and lower(j.status) <> 'cancelled')
        or exists (select 1 from public.order_items oi where oi.order_id = o.id and (
             exists (select 1 from public.packing_lists x where x.order_item_id = oi.id)
          or exists (select 1 from public.production_jobs x where x.order_item_id = oi.id)
          or exists (select 1 from public.b2b_dispatch_consignment_lines x where x.order_item_id = oi.id)
          or exists (select 1 from public.b2b_dispatch_handoff_lines x where x.order_item_id = oi.id)
          or exists (select 1 from public.b2b_dispatch_carton_items x where x.order_item_id = oi.id)
          or exists (select 1 from public.b2b_dispatch_residual_closures x where x.order_item_id = oi.id)
          or exists (select 1 from public.b2b_dispatch_events x where x.order_item_id = oi.id)))
    union all select 'STOCK_RESERVED', 'Stock is reserved for this order. Release the reservation first.'
      from o where exists (select 1 from public.inventory_reservations r
        where r.order_id = o.id and r.reserved_qty - r.fulfilled_qty - r.released_qty > 0)
    union all select 'PAYMENT_RECORDED', 'A payment is recorded on this order. Finance must settle it first.'
      from o where coalesce(o.advance_paid, 0) > 0 or coalesce(o.payment_cleared, false)
        or exists (select 1 from public.order_payments p where p.order_id = o.id
             and lower(coalesce(p.status, '')) <> 'rejected' and lower(coalesce(p.reversal_status, 'none')) in ('none', ''))
    union all select 'CREDIT_RESERVED', 'Customer credit is reserved for this order. Finance must release it first.'
      from o where exists (select 1 from public.credit_exposure_reservations c where c.order_id = o.id and c.state = 'active')
    union all select 'PROFORMA_ISSUED', 'A proforma invoice exists for this order. Finance must cancel it first.'
      from o where exists (select 1 from public.sales_order_proforma_invoices i where i.order_id = o.id and i.status <> 'CANCELLED')
  )
  select coalesce(jsonb_agg(jsonb_build_object('code', code, 'message', message)), '[]'::jsonb) from b
$$;

create or replace function public.get_order_amendment_facts_v1(p_order_id uuid)
returns jsonb language plpgsql stable security definer set search_path to ''
as $$
declare
  v_order public.orders%rowtype; v_version public.sales_order_commercial_versions%rowtype;
  v_blockers jsonb; v_role text := upper(coalesce(public.get_user_role(auth.uid()), '')); v_codes text[]; v_open boolean;
begin
  if auth.uid() is null or not coalesce(public.is_internal_staff(auth.uid()), false) then
    raise exception 'ORDER_CHANGE_ROLE_REQUIRED' using errcode = '42501';
  end if;
  select * into v_order from public.orders where id = p_order_id;
  if not found or (v_role = 'SALES_EXECUTIVE' and not public.is_account_manager(auth.uid(), v_order.company_id)) then
    raise exception 'ORDER_NOT_FOUND' using errcode = 'P0002';
  end if;
  select * into v_version from public.sales_order_commercial_versions v
   where v.order_id = p_order_id order by v.version_number desc limit 1;
  v_blockers := public.order_change_blockers_v1(p_order_id);
  v_codes := array(select x ->> 'code' from jsonb_array_elements(v_blockers) x);
  v_open := cardinality(v_codes) = 0;
  return jsonb_build_object(
    'order_id', v_order.id,
    'order_number', v_order.order_number,
    'order_status', v_order.status,
    'commercial_version_id', v_version.id,
    'commercial_version_number', coalesce(v_order.commercial_current_version, 0),
    'frozen_sales_order_value', coalesce(v_order.sales_order_value, 0),
    'finance_status', v_order.payment_status,
    'production_cutoff_reached', v_codes && array['ORDER_IN_FACTORY', 'ORDER_STATUS_TOO_LATE'],
    'packing_cutoff_reached', v_codes && array['ORDER_IN_FACTORY', 'ORDER_STATUS_TOO_LATE'],
    'dispatch_cutoff_reached', lower(coalesce(v_order.status, '')) in ('dispatched', 'in_transit', 'delivered', 'closed'),
    'amendment_allowed', v_open and v_role in ('ADMIN', 'SUPER_ADMIN', 'OPERATIONS_MANAGER', 'FINANCE_HEAD', 'SALES_EXECUTIVE'),
    'substitution_allowed', v_open and v_role in ('ADMIN', 'SUPER_ADMIN', 'OPERATIONS_MANAGER', 'FINANCE_HEAD', 'SALES_EXECUTIVE'),
    'cancellation_allowed', v_open and v_role in ('ADMIN', 'SUPER_ADMIN', 'OPERATIONS_MANAGER'),
    'cancellation_request', (select jsonb_build_object('requested_by', r.requested_by,
        'requested_by_name', (select p.full_name from public.profiles p where p.id = r.requested_by),
        'reason', r.reason, 'requested_at', r.requested_at)
      from public.order_cancellation_requests r
      where r.order_id = v_order.id and r.order_status is not distinct from v_order.status
        and r.commercial_version_id is not distinct from v_version.id),
    'blockers', v_blockers);
end $$;

-- Shared gate: role, evidence, replay, order lock, stale check, blockers. Returns the stored result on a replay.
create or replace function public.begin_order_change_v1(
  p_action text, p_order_id uuid, p_commercial_version_id uuid, p_expected_order_status text, p_reason text,
  p_correlation_id text, p_idempotency_key text, p_actor_id uuid, p_fingerprint text, p_check_blockers boolean
) returns jsonb language plpgsql security definer set search_path to ''
as $$
declare v_order public.orders%rowtype; v_event public.order_change_events%rowtype; v_blockers jsonb; v_current uuid; v_role text;
begin
  v_role := public.order_change_actor_role_v1(p_action);
  if p_actor_id is not null and p_actor_id <> auth.uid() then
    raise exception 'ORDER_CHANGE_ACTOR_MISMATCH' using errcode = '42501';
  end if;
  if length(btrim(coalesce(p_reason, ''))) not between 3 and 1000 then
    raise exception 'ORDER_CHANGE_REASON_REQUIRED' using errcode = '22023';
  end if;
  if length(btrim(coalesce(p_idempotency_key, ''))) not between 8 and 200 or nullif(btrim(p_correlation_id), '') is null then
    raise exception 'ORDER_CHANGE_EVIDENCE_REQUIRED' using errcode = '22023';
  end if;
  select * into v_order from public.orders where id = p_order_id for update;
  if not found or (v_role = 'SALES_EXECUTIVE' and not public.is_account_manager(auth.uid(), v_order.company_id)) then
    raise exception 'ORDER_NOT_FOUND' using errcode = 'P0002';
  end if;
  select * into v_event from public.order_change_events e where e.idempotency_key = btrim(p_idempotency_key);
  if found then
    if v_event.actor_id <> auth.uid() or v_event.request_fingerprint <> p_fingerprint then
      raise exception 'ORDER_CHANGE_IDEMPOTENCY_CONFLICT' using errcode = '23505';
    end if;
    return v_event.after_state || jsonb_build_object('ok', true, 'order_id', v_event.order_id, 'change_id', v_event.id, 'already_applied', true);
  end if;
  if p_expected_order_status is not null and p_expected_order_status is distinct from v_order.status then
    raise exception 'ORDER_CHANGED_SINCE_LOADED' using errcode = '40001';
  end if;
  if p_check_blockers then
    select v.id into v_current from public.sales_order_commercial_versions v
     where v.order_id = p_order_id order by v.version_number desc limit 1;
    if v_current is distinct from p_commercial_version_id then
      raise exception 'ORDER_CHANGED_SINCE_LOADED' using errcode = '40001';
    end if;
    v_blockers := public.order_change_blockers_v1(p_order_id);
    if jsonb_array_length(v_blockers) > 0 then
      return jsonb_build_object('ok', false, 'order_id', p_order_id, 'blockers', v_blockers);
    end if;
  end if;
  return null;
end $$;

create or replace function public.finish_order_change_v1(
  p_action text, p_order_id uuid, p_before jsonb, p_after jsonb, p_reason text, p_evidence_reference text,
  p_source_channel text, p_source_reference text, p_correlation_id text, p_idempotency_key text, p_fingerprint text
) returns jsonb language plpgsql security definer set search_path to ''
as $$
declare v_id uuid;
begin
  insert into public.order_change_events (order_id, action, before_state, after_state, reason, evidence_reference, source_channel,
    source_reference, correlation_id, idempotency_key, request_fingerprint, actor_id, actor_role)
  values (p_order_id, p_action, p_before, p_after, btrim(p_reason), nullif(btrim(p_evidence_reference), ''),
    coalesce(nullif(btrim(p_source_channel), ''), 'CENTRAL'), nullif(btrim(p_source_reference), ''), btrim(p_correlation_id),
    btrim(p_idempotency_key), p_fingerprint, auth.uid(), public.order_change_actor_role_v1(p_action))
  returning id into v_id;
  return p_after || jsonb_build_object('ok', true, 'order_id', p_order_id, 'change_id', v_id, 'already_applied', false);
end $$;

-- The first call records the request and changes nothing. A different ADMIN or SUPER_ADMIN calling it cancels
-- the order. A request lapses when the order's status or commercial version moves.
create or replace function public.request_order_cancellation_v1(
  p_order_id uuid, p_commercial_version_id uuid, p_expected_order_status text, p_reason text, p_evidence_reference text,
  p_source_channel text, p_source_reference text, p_correlation_id text, p_idempotency_key text, p_actor_id uuid
) returns jsonb language plpgsql security definer set search_path to ''
as $$
declare
  v_gate jsonb; v_print text := md5(jsonb_build_array('cancel', p_order_id, p_commercial_version_id, btrim(p_reason))::text);
  v_old text; v_request public.order_cancellation_requests%rowtype;
begin
  v_gate := public.begin_order_change_v1('cancel', p_order_id, p_commercial_version_id, p_expected_order_status, p_reason,
    p_correlation_id, p_idempotency_key, p_actor_id, v_print, true);
  if v_gate is not null then return v_gate; end if;
  select status into v_old from public.orders where id = p_order_id;
  select * into v_request from public.order_cancellation_requests r where r.order_id = p_order_id;
  if not found or v_request.order_status is distinct from v_old
     or v_request.commercial_version_id is distinct from p_commercial_version_id then
    insert into public.order_cancellation_requests (order_id, requested_by, reason, order_status, commercial_version_id)
    values (p_order_id, auth.uid(), btrim(p_reason), v_old, p_commercial_version_id)
    on conflict (order_id) do update set requested_by = excluded.requested_by, reason = excluded.reason,
      order_status = excluded.order_status, commercial_version_id = excluded.commercial_version_id, requested_at = now();
    return public.finish_order_change_v1('cancel_request', p_order_id, jsonb_build_object('status', v_old),
      jsonb_build_object('previous_status', v_old, 'new_status', v_old, 'pending_approval', true), p_reason, p_evidence_reference,
      p_source_channel, p_source_reference, p_correlation_id, p_idempotency_key, v_print);
  end if;
  if v_request.requested_by = auth.uid()
     or upper(coalesce(public.get_user_role(auth.uid()), '')) not in ('ADMIN', 'SUPER_ADMIN') then
    raise exception 'ORDER_CANCEL_SECOND_PERSON_REQUIRED' using errcode = '42501';
  end if;
  update public.orders set status = 'cancelled' where id = p_order_id;
  delete from public.order_cancellation_requests where order_id = p_order_id;
  return public.finish_order_change_v1('cancel', p_order_id, jsonb_build_object('status', v_old, 'requested_by', v_request.requested_by,
      'request_reason', v_request.reason),
    jsonb_build_object('previous_status', v_old, 'new_status', 'cancelled'), p_reason, p_evidence_reference,
    p_source_channel, p_source_reference, p_correlation_id, p_idempotency_key, v_print);
end $$;

create or replace function public.order_change_lines_v1(p_order_id uuid)
returns jsonb language sql stable security definer set search_path to ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object('order_item_id', oi.id, 'product_id', oi.product_id, 'quantity', oi.quantity,
    'pack_size', oi.pack_size, 'carton_type', oi.carton_type, 'notes', oi.notes) order by oi.id), '[]'::jsonb)
  from public.order_items oi where oi.order_id = p_order_id
$$;

create or replace function public.apply_order_line_change_v1(
  p_action text, p_order_id uuid, p_lines jsonb, p_reason text, p_evidence_reference text, p_source_channel text,
  p_source_reference text, p_correlation_id text, p_idempotency_key text, p_fingerprint text, p_note jsonb
) returns jsonb language plpgsql security definer set search_path to ''
as $$
declare v_before jsonb := public.order_change_lines_v1(p_order_id); v_order public.orders%rowtype; v_old uuid; v_new uuid; v_value numeric;
begin
  select * into v_order from public.orders where id = p_order_id;
  select v.id into v_old from public.sales_order_commercial_versions v where v.order_id = p_order_id order by v.version_number desc limit 1;
  select r.commercial_version_id into v_new from public.amend_sales_order_commercial_v1(p_order_id,
    coalesce(v_order.commercial_current_version, 0), p_lines, btrim(p_reason), btrim(p_correlation_id), 'order-change:' || btrim(p_idempotency_key)) r;
  select sales_order_value into v_value from public.orders where id = p_order_id;
  return public.finish_order_change_v1(p_action, p_order_id,
    jsonb_build_object('lines', v_before, 'sales_order_value', v_order.sales_order_value),
    jsonb_build_object('previous_status', v_order.status, 'new_status', v_order.status, 'previous_commercial_version_id', v_old,
      'new_commercial_version_id', v_new, 'sales_order_value', v_value, 'lines', public.order_change_lines_v1(p_order_id)) || coalesce(p_note, '{}'::jsonb),
    p_reason, p_evidence_reference, p_source_channel, p_source_reference, p_correlation_id, p_idempotency_key, p_fingerprint);
end $$;

create or replace function public.request_order_amendment_v1(
  p_order_id uuid, p_commercial_version_id uuid, p_expected_order_status text, p_reason text, p_evidence_reference text,
  p_line_changes jsonb, p_source_channel text, p_source_reference text, p_correlation_id text, p_idempotency_key text, p_actor_id uuid
) returns jsonb language plpgsql security definer set search_path to ''
as $$
declare
  v_gate jsonb; v_print text := md5(jsonb_build_array('amend', p_order_id, p_commercial_version_id, p_line_changes, btrim(p_reason))::text);
  v_lines jsonb; v_current jsonb;
begin
  v_gate := public.begin_order_change_v1('amend', p_order_id, p_commercial_version_id, p_expected_order_status, p_reason,
    p_correlation_id, p_idempotency_key, p_actor_id, v_print, true);
  if v_gate is not null then return v_gate; end if;
  if jsonb_typeof(p_line_changes) is distinct from 'array' or jsonb_array_length(p_line_changes) = 0
     or exists (select 1 from jsonb_to_recordset(p_line_changes) c(order_item_id uuid, new_quantity numeric, remove boolean)
       where not exists (select 1 from public.order_items oi where oi.id = c.order_item_id and oi.order_id = p_order_id)
          or (not coalesce(c.remove, false) and (c.new_quantity is null or c.new_quantity = 'NaN'::numeric
              or c.new_quantity <= 0 or c.new_quantity > 1000000)))
     or (select count(*) <> count(distinct c.order_item_id) from jsonb_to_recordset(p_line_changes) c(order_item_id uuid)) then
    raise exception 'ORDER_CHANGE_LINES_INVALID' using errcode = '22023';
  end if;
  v_current := public.order_change_lines_v1(p_order_id);
  select coalesce(jsonb_agg(case when c.order_item_id is null then l else jsonb_set(l, '{quantity}', to_jsonb(c.new_quantity)) end), '[]'::jsonb)
    into v_lines
  from jsonb_array_elements(v_current) l
  left join jsonb_to_recordset(p_line_changes) c(order_item_id uuid, new_quantity numeric, remove boolean)
    on c.order_item_id = (l ->> 'order_item_id')::uuid
  where not coalesce(c.remove, false);
  if jsonb_array_length(v_lines) = 0 then
    raise exception 'ORDER_CHANGE_WOULD_EMPTY_ORDER' using errcode = '22023';
  end if;
  if v_lines = v_current then
    raise exception 'ORDER_CHANGE_NOTHING_CHANGED' using errcode = '22023';
  end if;
  return public.apply_order_line_change_v1('amend', p_order_id, v_lines, p_reason, p_evidence_reference, p_source_channel,
    p_source_reference, p_correlation_id, p_idempotency_key, v_print, null);
end $$;

create or replace function public.request_order_substitution_v1(
  p_order_id uuid, p_commercial_version_id uuid, p_expected_order_status text, p_order_item_id uuid, p_replacement_product_id uuid,
  p_new_quantity numeric, p_reason text, p_evidence_reference text, p_customer_approval_reference text, p_source_channel text,
  p_source_reference text, p_correlation_id text, p_idempotency_key text, p_actor_id uuid
) returns jsonb language plpgsql security definer set search_path to ''
as $$
declare
  v_gate jsonb; v_lines jsonb; v_item public.order_items%rowtype;
  v_print text := md5(jsonb_build_array('substitute', p_order_id, p_commercial_version_id, p_order_item_id, p_replacement_product_id,
    p_new_quantity, btrim(p_reason), btrim(p_customer_approval_reference))::text);
begin
  v_gate := public.begin_order_change_v1('substitute', p_order_id, p_commercial_version_id, p_expected_order_status, p_reason,
    p_correlation_id, p_idempotency_key, p_actor_id, v_print, true);
  if v_gate is not null then return v_gate; end if;
  -- A customer must have agreed to receive a different product.
  if length(btrim(coalesce(p_customer_approval_reference, ''))) not between 3 and 500 then
    raise exception 'ORDER_CHANGE_CUSTOMER_APPROVAL_REQUIRED' using errcode = '22023';
  end if;
  select * into v_item from public.order_items oi where oi.id = p_order_item_id and oi.order_id = p_order_id;
  if not found or p_new_quantity is null or p_new_quantity = 'NaN'::numeric or p_new_quantity <= 0 or p_new_quantity > 1000000
     or p_replacement_product_id is null or p_replacement_product_id = v_item.product_id
     or not exists (select 1 from public.products p where p.id = p_replacement_product_id) then
    raise exception 'ORDER_CHANGE_LINES_INVALID' using errcode = '22023';
  end if;
  -- Pack size and carton type belong to the old product, so the new line starts without them.
  select coalesce(jsonb_agg(l), '[]'::jsonb) || jsonb_build_array(jsonb_build_object('product_id', p_replacement_product_id,
      'quantity', p_new_quantity, 'notes', v_item.notes))
    into v_lines
  from jsonb_array_elements(public.order_change_lines_v1(p_order_id)) l where (l ->> 'order_item_id')::uuid <> p_order_item_id;
  return public.apply_order_line_change_v1('substitute', p_order_id, v_lines, p_reason, p_evidence_reference, p_source_channel,
    p_source_reference, p_correlation_id, p_idempotency_key, v_print,
    jsonb_build_object('customer_approval_reference', btrim(p_customer_approval_reference)));
end $$;

create or replace function public.override_order_priority_v1(p_order_id uuid, p_dispatch_urgency text, p_reason text, p_idempotency_key text)
returns jsonb language plpgsql security definer set search_path to ''
as $$
declare v_gate jsonb; v_order public.orders%rowtype; v_print text := md5(jsonb_build_array('priority', p_order_id, p_dispatch_urgency, btrim(p_reason))::text);
begin
  if p_dispatch_urgency is null or p_dispatch_urgency not in ('panic', 'standard') then
    raise exception 'ORDER_PRIORITY_INVALID' using errcode = '22023';
  end if;
  v_gate := public.begin_order_change_v1('priority', p_order_id, null, null, p_reason, p_idempotency_key, p_idempotency_key, null, v_print, false);
  if v_gate is not null then return v_gate; end if;
  select * into v_order from public.orders where id = p_order_id;
  if lower(coalesce(v_order.status, '')) in ('draft', 'cart', 'dispatched', 'in_transit', 'delivered', 'closed', 'cancelled', 'canceled', 'rejected') then
    raise exception 'ORDER_NOT_ACTIVE' using errcode = '55000';
  end if;
  update public.orders set dispatch_urgency = p_dispatch_urgency where id = p_order_id;
  return public.finish_order_change_v1('priority', p_order_id, jsonb_build_object('dispatch_urgency', v_order.dispatch_urgency),
    jsonb_build_object('dispatch_urgency', p_dispatch_urgency), p_reason, null, 'CENTRAL', null, p_idempotency_key, p_idempotency_key, v_print);
end $$;

create or replace function public.reassign_order_owner_v1(p_order_id uuid, p_to_user_id uuid, p_reason text, p_idempotency_key text)
returns jsonb language plpgsql security definer set search_path to ''
as $$
declare v_gate jsonb; v_old uuid; v_print text := md5(jsonb_build_array('owner', p_order_id, p_to_user_id, btrim(p_reason))::text);
begin
  if p_to_user_id is null or not coalesce(public.is_internal_staff(p_to_user_id), false) then
    raise exception 'ORDER_OWNER_NOT_STAFF' using errcode = '22023';
  end if;
  v_gate := public.begin_order_change_v1('owner', p_order_id, null, null, p_reason, p_idempotency_key, p_idempotency_key, null, v_print, false);
  if v_gate is not null then return v_gate; end if;
  select owner_user_id into v_old from public.order_owner_assignments where order_id = p_order_id;
  insert into public.order_owner_assignments (order_id, owner_user_id, assigned_by) values (p_order_id, p_to_user_id, auth.uid())
  on conflict (order_id) do update set owner_user_id = excluded.owner_user_id, assigned_by = excluded.assigned_by, assigned_at = now();
  return public.finish_order_change_v1('owner', p_order_id, jsonb_build_object('owner_user_id', v_old),
    jsonb_build_object('owner_user_id', p_to_user_id), p_reason, null, 'CENTRAL', null, p_idempotency_key, p_idempotency_key, v_print);
end $$;

do $$
declare f text;
begin
  -- Helpers are only called from the functions below, which check the caller themselves.
  foreach f in array array['prevent_order_change_event_mutation_v1()', 'order_change_actor_role_v1(text)', 'order_change_blockers_v1(uuid)',
    'begin_order_change_v1(text,uuid,uuid,text,text,text,text,uuid,text,boolean)',
    'finish_order_change_v1(text,uuid,jsonb,jsonb,text,text,text,text,text,text,text)', 'order_change_lines_v1(uuid)',
    'apply_order_line_change_v1(text,uuid,jsonb,text,text,text,text,text,text,text,jsonb)',
    'get_order_amendment_facts_v1(uuid)', 'request_order_cancellation_v1(uuid,uuid,text,text,text,text,text,text,text,uuid)',
    'request_order_amendment_v1(uuid,uuid,text,text,text,jsonb,text,text,text,text,uuid)',
    'request_order_substitution_v1(uuid,uuid,text,uuid,uuid,numeric,text,text,text,text,text,text,text,uuid)',
    'override_order_priority_v1(uuid,text,text,text)', 'reassign_order_owner_v1(uuid,uuid,text,text)'] loop
    execute 'revoke all on function public.' || f || ' from public, anon, authenticated';
  end loop;
  foreach f in array array['get_order_amendment_facts_v1(uuid)', 'request_order_cancellation_v1(uuid,uuid,text,text,text,text,text,text,text,uuid)',
    'request_order_amendment_v1(uuid,uuid,text,text,text,jsonb,text,text,text,text,uuid)',
    'request_order_substitution_v1(uuid,uuid,text,uuid,uuid,numeric,text,text,text,text,text,text,text,uuid)',
    'override_order_priority_v1(uuid,text,text,text)', 'reassign_order_owner_v1(uuid,uuid,text,text)'] loop
    execute 'grant execute on function public.' || f || ' to authenticated';
  end loop;
  -- Order lines now change only through the checks and audit above, never by calling the amendment writer directly.
  revoke execute on function public.amend_sales_order_commercial_v1(uuid, integer, jsonb, text, text, text) from authenticated;
end $$;
