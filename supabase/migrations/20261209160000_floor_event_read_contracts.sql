-- Existing custody RPCs remain the only writers. These projections cannot
-- manufacture a handoff or acknowledgment from direct user input.
create or replace function public.rgs_pull_order_matching_v1(p_order_id uuid)
returns table(reservation_id uuid, sku text, available numeric, allocated numeric, short numeric, received numeric)
language sql stable security invoker set search_path = '' as $$
  select r.id, r.sku, b.available_qty, r.reserved_qty,
    greatest(r.requested_qty - r.reserved_qty - r.fulfilled_qty, 0),
    (select sum(e.acknowledged_qty) from public.rgs_issue_events e
      where e.reservation_id = r.id and e.acknowledged_at is not null)
  from public.inventory_reservations r
  left join public.inventory_stock_balances b
    on b.product_id = r.product_id and b.sku = r.sku and b.location_code = r.location_code
  where r.order_id = p_order_id and r.location_code = 'FINISHED_GOODS'
    and public.get_user_role(auth.uid()) in ('STORE_READY_GOODS','RGS_ADMIN','STORE_INCHARGE',
      'PRODUCTION_MANAGER','ADMIN','SUPER_ADMIN')
$$;

create or replace function public.floor_packing_ok_v1(p_issue_id uuid)
returns table(event_type text, source_id uuid, occurred_at timestamptz, acknowledged_at timestamptz)
language sql stable security invoker set search_path = '' as $$
  select 'packing_ok'::text, e.id, e.issued_at, e.acknowledged_at
  from public.rgs_issue_events e
  join public.inventory_reservations r on r.id = e.reservation_id
  join public.b2b_assembly_3pgs_requirements q on q.requirement_number = e.destination_reference
    and q.product_id = e.product_id and q.sku = e.sku
  where e.id = p_issue_id and e.destination_type = 'pna' and r.demand_source_type = 'pna'
    and r.demand_reference = q.requirement_number and r.product_id = q.product_id and r.sku = q.sku
    and r.source_department = '3PGS' and e.issued_by is not null
$$;

create or replace function public.floor_ready_to_collect_v1(p_handoff_id uuid)
returns table(event_type text, source_id uuid, occurred_at timestamptz, acknowledged_at timestamptz, status text)
language sql stable security invoker set search_path = '' as $$
  select 'ready_to_collect'::text, h.id, h.declared_at, h.received_at, h.status
  from public.b2b_dispatch_handoffs h where h.id = p_handoff_id
    and h.source_department = 'PACKING_ASSEMBLY' and h.issued_by is not null
    and h.status <> 'cancelled'
$$;

create or replace function public.packing_sla_clock_v1(
  p_bucket public.packing_demand_bucket_v1, p_released_at timestamptz, p_committed_due_at timestamptz
)
returns table(started_at timestamptz, target_at timestamptz, due_at timestamptz)
language sql stable set search_path = '' as $$
  select p_released_at,
    case when p_bucket = 'ecommerce' then p_released_at + interval '6 hours' end,
    case when p_bucket = 'ecommerce' then p_released_at + interval '7 hours'
         when p_bucket in ('wedding','b2b') and p_committed_due_at >= p_released_at then p_committed_due_at end
  where p_bucket is not null and p_released_at is not null
$$;

revoke all on function public.rgs_pull_order_matching_v1(uuid), public.floor_packing_ok_v1(uuid),
  public.floor_ready_to_collect_v1(uuid),
  public.packing_sla_clock_v1(public.packing_demand_bucket_v1,timestamptz,timestamptz)
  from public, anon, authenticated;
grant execute on function public.rgs_pull_order_matching_v1(uuid), public.floor_packing_ok_v1(uuid),
  public.floor_ready_to_collect_v1(uuid),
  public.packing_sla_clock_v1(public.packing_demand_bucket_v1,timestamptz,timestamptz)
  to authenticated;
