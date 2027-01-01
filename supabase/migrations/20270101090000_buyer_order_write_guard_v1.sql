-- Release audit G1-11: a buyer could change order status fields, packed
-- quantity and dispatch dates by writing the tables directly, with no log.
-- Every Appverse buyer client writes through SECURITY DEFINER RPCs, so direct
-- buyer writes are narrowed to what the policies were meant for. Staff paths
-- are unchanged.

-- Order lines: no direct buyer insert, update or delete.
drop policy if exists "Buyers update own order_items" on public.order_items;
drop policy if exists "Buyers delete own order_items" on public.order_items;

drop policy if exists "Buyers insert own order_items" on public.order_items;
create policy "Buyers insert own order_items"
  on public.order_items for insert to public
  with check (
    (
      public.is_internal_staff(auth.uid())
      and upper(coalesce(public.get_user_role(auth.uid()),'')) not in
        ('GATE_SECURITY','SECURITY_CONTROL')
    )
    or upper(coalesce(public.get_user_role(auth.uid()),'')) in ('ADMIN','SUPER_ADMIN')
  );

-- Orders: a buyer's direct update may only change the listed columns.
-- SECURITY INVOKER on purpose: current_user must be the caller's role, so
-- definer RPCs and service-role writers are not affected.
create or replace function public.guard_buyer_order_direct_write_v1()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
declare
  v_allowed text[] := array['payment_receipt_url'];
begin
  if current_user <> 'authenticated'
     or pg_trigger_depth() > 1
     or coalesce(public.is_internal_staff(auth.uid()), false) then
    return new;
  end if;
  if old.status = 'draft' then
    v_allowed := v_allowed || array['requested_dispatch_date','dispatch_urgency'];
  end if;
  if (to_jsonb(new) - v_allowed) is distinct from (to_jsonb(old) - v_allowed) then
    raise exception 'ORDER_BUYER_WRITE_NOT_ALLOWED' using errcode = '42501';
  end if;
  return new;
end $$;

revoke all on function public.guard_buyer_order_direct_write_v1() from public, anon, authenticated;

-- "aa_" so it sees the caller's row before other BEFORE triggers touch it.
drop trigger if exists aa_guard_buyer_order_direct_write on public.orders;
create trigger aa_guard_buyer_order_direct_write
  before update on public.orders
  for each row execute function public.guard_buyer_order_direct_write_v1();

-- Record who changes fulfilment fields.
create or replace function public.audit_order_fulfilment_change_v1()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_keys text[] := case tg_table_name
    when 'order_items' then array['production_status','actual_packed_qty']
    else array['requested_dispatch_date','estimated_despatch_date','admin_promised_date']
  end;
  v_old jsonb;
  v_new jsonb;
begin
  select jsonb_object_agg(k, to_jsonb(old) -> k), jsonb_object_agg(k, to_jsonb(new) -> k)
    into v_old, v_new
    from unnest(v_keys) as k
   where to_jsonb(old) -> k is distinct from to_jsonb(new) -> k;
  if v_new is not null then
    insert into public.audit_logs
      (actor_id, module_name, entity_name, entity_id, action_type, old_value, new_value)
    values
      (auth.uid(), 'orders', tg_table_name, new.id::text, 'fulfilment_field_change', v_old, v_new);
  end if;
  return null;
end $$;

revoke all on function public.audit_order_fulfilment_change_v1() from public, anon, authenticated;

drop trigger if exists trg_audit_order_item_fulfilment on public.order_items;
create trigger trg_audit_order_item_fulfilment
  after update on public.order_items
  for each row execute function public.audit_order_fulfilment_change_v1();

drop trigger if exists trg_audit_order_fulfilment on public.orders;
create trigger trg_audit_order_fulfilment
  after update on public.orders
  for each row execute function public.audit_order_fulfilment_change_v1();
