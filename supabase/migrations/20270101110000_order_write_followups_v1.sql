-- Follow-ups to release audit G1-11 (20270101090000).

-- 1. Buyers create orders only through SECURITY DEFINER RPCs, so the direct
-- table insert paths are removed. Staff paths are unchanged.
drop policy if exists "Buyers insert own orders" on public.orders;
drop policy if exists "Buyers insert own company orders" on public.orders;
create policy "Buyers insert own company orders"
  on public.orders for insert to public
  with check (
    (
      public.is_internal_staff(auth.uid())
      and not (upper(coalesce(public.get_user_role(auth.uid()),'')) in
        ('GATE_SECURITY','SECURITY_CONTROL'))
    )
    or upper(coalesce(public.get_user_role(auth.uid()),'')) in ('ADMIN','SUPER_ADMIN')
  );

-- 2. Only roles that run production and dispatch may change fulfilment fields
-- by direct write. Definer RPCs and service-role writers are not affected.
create or replace function public.can_write_fulfilment_fields_v1()
returns boolean
language sql
stable
set search_path = pg_catalog, public
as $$
  select upper(coalesce(public.get_user_role(auth.uid()),'')) in (
    'SUPER_ADMIN','ADMIN','OWNER','OPERATIONS_MANAGER',
    'PRODUCTION_MANAGER','ASSEMBLY_MANAGER','PACKING_SUPERVISOR',
    'DISPATCH_HEAD','DISPATCH_MANAGER','DISPATCH_INCHARGE',
    'STORE_INCHARGE','STORE_READY_GOODS','STORE_3RD_PARTY','RGS_ADMIN',
    'HOD_ARABIC','HOD_ASSEMBLY','HOD_BAKERY','HOD_CHOCOLATE','HOD_DATES',
    'HOD_DRAGEES','HOD_FUSION','HOD_NUTS',
    'PROD_ARABIC_SWEETS','PROD_BAKERY','PROD_CHOCOLATE','PROD_DATES',
    'PROD_DRAGEES','PROD_FUSION','PROD_NUTS'
  )
$$;

revoke all on function public.can_write_fulfilment_fields_v1() from public, anon;
grant execute on function public.can_write_fulfilment_fields_v1() to authenticated, service_role;

create or replace function public.guard_staff_fulfilment_write_v1()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
declare
  v_keys text[] := case tg_table_name
    when 'order_items' then array['production_status','actual_packed_qty']
    else array['requested_dispatch_date','estimated_despatch_date','admin_promised_date']
  end;
begin
  if current_user <> 'authenticated'
     or pg_trigger_depth() > 1
     or not coalesce(public.is_internal_staff(auth.uid()), false) then
    return new;
  end if;
  if exists (select 1 from unnest(v_keys) as k
              where to_jsonb(old) -> k is distinct from to_jsonb(new) -> k)
     and not public.can_write_fulfilment_fields_v1() then
    raise exception 'FULFILMENT_FIELD_ROLE_NOT_ALLOWED' using errcode = '42501';
  end if;
  return new;
end $$;

revoke all on function public.guard_staff_fulfilment_write_v1() from public, anon, authenticated;

-- "aa_" so it sees the caller's row before other BEFORE triggers touch it.
drop trigger if exists aa_guard_staff_fulfilment_write on public.order_items;
create trigger aa_guard_staff_fulfilment_write
  before update on public.order_items
  for each row execute function public.guard_staff_fulfilment_write_v1();

drop trigger if exists aa_guard_staff_fulfilment_write on public.orders;
create trigger aa_guard_staff_fulfilment_write
  before update on public.orders
  for each row execute function public.guard_staff_fulfilment_write_v1();
