-- reorder_alerts existed without a producer or a reader. A reminder is raised when a company with at least
-- three order days goes past its own usual gap between orders. Nothing is sent to the customer.

create unique index if not exists reorder_alerts_one_per_last_order on public.reorder_alerts (company_id, last_order_id);

create or replace function public.reorder_reminder_role_v1()
returns text language plpgsql stable security definer set search_path to ''
as $$
declare v_role text := upper(coalesce(public.get_user_role(auth.uid()), ''));
begin
  if auth.uid() is null or not coalesce(public.is_internal_staff(auth.uid()), false)
     or v_role not in ('ADMIN', 'SUPER_ADMIN', 'OPERATIONS_MANAGER', 'SALES_EXECUTIVE') then
    raise exception 'REORDER_ROLE_REQUIRED' using errcode = '42501';
  end if;
  return v_role;
end $$;

create or replace function public.refresh_reorder_alerts_v1()
returns jsonb language plpgsql security definer set search_path to ''
as $$
declare v_opened integer; v_converted integer; v_woken integer; v_today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  perform public.reorder_reminder_role_v1();
  perform pg_advisory_xact_lock(hashtextextended('reorder-alerts-refresh', 0));

  -- A reminder whose own order was since cancelled or voided no longer describes the customer.
  update public.reorder_alerts a set status = 'dismissed', resolved_at = now(), updated_at = now()
  from public.orders l
  where l.id = a.last_order_id and a.status in ('open', 'contacted', 'snoozed')
    and (lower(coalesce(l.status, '')) in ('draft', 'cart', 'cancelled', 'canceled', 'rejected')
      or coalesce(l.is_waste, false) or coalesce(l.is_duplicate, false));

  -- The newer order that closed a reminder fell through, so the customer is overdue again.
  update public.reorder_alerts a set status = 'open', resolved_at = null, snoozed_until = null, updated_at = now()
  from public.orders l
  where l.id = a.last_order_id and a.status = 'converted'
    and lower(coalesce(l.status, '')) not in ('draft', 'cart', 'cancelled', 'canceled', 'rejected')
    and not coalesce(l.is_waste, false) and not coalesce(l.is_duplicate, false)
    and not exists (select 1 from public.orders o
      where o.company_id = a.company_id and o.created_at > l.created_at
        and lower(coalesce(o.status, '')) not in ('draft', 'cart', 'cancelled', 'canceled', 'rejected')
        and not coalesce(o.is_waste, false) and not coalesce(o.is_duplicate, false));

  update public.reorder_alerts a set status = 'converted', resolved_at = now(), updated_at = now()
  where a.status in ('open', 'contacted', 'snoozed') and exists (
    select 1 from public.orders o join public.orders l on l.id = a.last_order_id
    where o.company_id = a.company_id and o.created_at > l.created_at
      and lower(coalesce(o.status, '')) not in ('draft', 'cart', 'cancelled', 'canceled', 'rejected')
      and not coalesce(o.is_waste, false) and not coalesce(o.is_duplicate, false));
  get diagnostics v_converted = row_count;

  update public.reorder_alerts a set status = 'open', snoozed_until = null, updated_at = now()
  where a.status = 'snoozed' and a.snoozed_until <= v_today;
  get diagnostics v_woken = row_count;

  with real_orders as (
    select o.company_id, o.id, o.created_at, (o.created_at at time zone 'Asia/Kolkata')::date d
    from public.orders o
    where o.company_id is not null and lower(coalesce(o.status, '')) not in ('draft', 'cart', 'cancelled', 'canceled', 'rejected')
      and not coalesce(o.is_waste, false) and not coalesce(o.is_duplicate, false)
  ), days as (select distinct company_id, d from real_orders),
  gaps as (select company_id, d, d - lag(d) over (partition by company_id order by d) gap from days),
  rhythm as (
    select company_id, max(d) last_day, greatest(3, ceil(percentile_cont(0.5) within group (order by gap)))::int usual_gap
    from gaps group by company_id having count(gap) >= 2
  )
  insert into public.reorder_alerts (company_id, sales_exec_id, last_order_id, expected_on, status, reason_code)
  select r.company_id, u.id, (select x.id from real_orders x where x.company_id = r.company_id order by x.created_at desc, x.id limit 1),
    r.last_day + r.usual_gap, 'open', 'USUAL_REORDER_DATE_PASSED'
  from rhythm r
  join public.companies c on c.id = r.company_id and lower(coalesce(c.status, '')) in ('active', 'approved')
  left join public.users u on u.id = c.account_manager_id
  where r.last_day + r.usual_gap < v_today
  on conflict (company_id, last_order_id) do nothing;
  get diagnostics v_opened = row_count;
  return jsonb_build_object('opened', v_opened, 'converted', v_converted, 'woken', v_woken);
end $$;

create or replace function public.list_reorder_alerts_v1()
returns table (alert_id uuid, company_id uuid, company_name text, sales_exec_id uuid, sales_exec_name text, last_order_id uuid,
  last_order_number text, last_order_at timestamptz, expected_on date, status text, snoozed_until date, contacted_at timestamptz, notes text)
language plpgsql stable security definer set search_path to ''
as $$
declare v_role text := public.reorder_reminder_role_v1();
begin
  return query
  select a.id, a.company_id, c.business_name, a.sales_exec_id, p.full_name, a.last_order_id, o.order_number, o.created_at,
    a.expected_on, a.status, a.snoozed_until, a.contacted_at, a.resolution_notes
  from public.reorder_alerts a
  join public.companies c on c.id = a.company_id
  left join public.orders o on o.id = a.last_order_id
  left join public.profiles p on p.id = a.sales_exec_id
  where a.status in ('open', 'contacted', 'snoozed')
    and (v_role <> 'SALES_EXECUTIVE' or a.sales_exec_id = auth.uid() or public.is_account_manager(auth.uid(), a.company_id))
  order by a.expected_on, c.business_name, a.id limit 500;
end $$;

create or replace function public.update_reorder_alert_v1(p_alert_id uuid, p_status text, p_note text default null, p_snoozed_until date default null)
returns jsonb language plpgsql security definer set search_path to ''
as $$
declare v_role text := public.reorder_reminder_role_v1(); v_alert public.reorder_alerts%rowtype; v_today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  if p_status is null or p_status not in ('contacted', 'snoozed', 'dismissed') or length(coalesce(p_note, '')) > 1000
     or (p_status = 'snoozed' and (p_snoozed_until is null or p_snoozed_until <= v_today or p_snoozed_until > v_today + 180)) then
    raise exception 'REORDER_UPDATE_INVALID' using errcode = '22023';
  end if;
  select * into v_alert from public.reorder_alerts a where a.id = p_alert_id for update;
  if not found or (v_role = 'SALES_EXECUTIVE' and v_alert.sales_exec_id is distinct from auth.uid()
       and not public.is_account_manager(auth.uid(), v_alert.company_id)) then
    raise exception 'REORDER_ALERT_NOT_FOUND' using errcode = 'P0002';
  end if;
  if v_alert.status not in ('open', 'contacted', 'snoozed') then
    raise exception 'REORDER_ALERT_CLOSED' using errcode = '55000';
  end if;
  update public.reorder_alerts a set status = p_status, updated_at = now(),
    contacted_at = case when p_status = 'contacted' then now() else a.contacted_at end,
    snoozed_until = case when p_status = 'snoozed' then p_snoozed_until end,
    resolved_at = case when p_status = 'dismissed' then now() end,
    resolution_notes = coalesce(nullif(btrim(p_note), ''), a.resolution_notes)
  where a.id = p_alert_id;
  return jsonb_build_object('alert_id', p_alert_id, 'status', p_status);
end $$;

revoke all on function public.reorder_reminder_role_v1() from public, anon, authenticated;
revoke all on function public.refresh_reorder_alerts_v1() from public, anon;
revoke all on function public.list_reorder_alerts_v1() from public, anon;
revoke all on function public.update_reorder_alert_v1(uuid, text, text, date) from public, anon;
grant execute on function public.refresh_reorder_alerts_v1() to authenticated;
grant execute on function public.list_reorder_alerts_v1() to authenticated;
grant execute on function public.update_reorder_alert_v1(uuid, text, text, date) to authenticated;
