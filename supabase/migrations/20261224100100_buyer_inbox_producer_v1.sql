-- The Buyers app reads buyer_notifications_v1, but nothing ever wrote a row for a buyer.
-- These triggers add in-app inbox rows only. They send no WhatsApp, email, SMS or push message.

create or replace function public.customer_order_stage_v1(p_status text)
returns text language sql immutable set search_path to ''
as $$
  -- Same grouping as customer_order_status_v1.
  select case
    when lower(p_status) in ('draft', 'cart') then 'draft'
    when lower(p_status) = 'submitted' then 'order_received'
    when lower(p_status) in ('awaiting_advance', 'awaiting_payment') then 'payment_pending'
    when lower(p_status) in ('manufacturing', 'in_production') then 'in_production'
    when lower(p_status) in ('assembled', 'packing') then 'packing'
    when lower(p_status) in ('packed_ready', 'cleared_for_dispatch') then 'ready_for_dispatch'
    when lower(p_status) = 'dispatched' then 'dispatched'
    when lower(p_status) = 'delivered' then 'delivered'
    when lower(p_status) = 'closed' then 'closed'
    when lower(p_status) in ('cancelled', 'canceled') then 'cancelled'
    when lower(p_status) = 'rejected' then 'rejected'
    else 'processing'
  end
$$;

-- One row per approved buyer of the company; the same people customer_buyer_eligible_company_id accepts.
create or replace function public.add_buyer_inbox_message_v1(p_company_id uuid, p_type text, p_message text)
returns integer language plpgsql security definer set search_path to ''
as $$
declare v_count integer;
begin
  insert into public.notifications (company_id, user_id, type, message, is_read)
  select p.company_id, p.id, p_type, p_message, false
  from public.profiles p
  join public.companies c on c.id = p.company_id
  where p.company_id = p_company_id
    and p.is_approved is true
    and lower(coalesce(p.status, '')) = 'approved'
    and lower(coalesce(p.role, '')) in ('b2b_buyer', 'buyer')
    and lower(coalesce(c.status, '')) in ('active', 'approved')
    and not coalesce(public.is_internal_staff(p.id), false)
    and exists (select 1 from auth.users a where a.id = p.id)
    and not exists (select 1 from public.users u where u.id = p.id and (u.is_active is false or u.deleted_at is not null));
  get diagnostics v_count = row_count;
  return v_count;
end $$;

create or replace function public.buyer_inbox_on_order_stage_v1()
returns trigger language plpgsql security definer set search_path to ''
as $$
declare
  v_stage text := public.customer_order_stage_v1(new.status);
  v_name text := coalesce('Order ' || nullif(btrim(new.order_number), ''), 'Your order');
  v_text text;
begin
  if new.company_id is null or v_stage = public.customer_order_stage_v1(old.status)
     or coalesce(new.is_waste, false) or coalesce(new.is_duplicate, false) or new.order_origin = 'LEGACY_ERP' then
    return null;
  end if;
  v_text := case v_stage
    when 'payment_pending' then v_name || ' is waiting for payment.'
    when 'in_production' then v_name || ' is now in production.'
    when 'packing' then v_name || ' is being packed.'
    when 'ready_for_dispatch' then v_name || ' is packed and ready for dispatch.'
    when 'dispatched' then v_name || ' has been dispatched.'
    when 'delivered' then v_name || ' has been delivered.'
    when 'cancelled' then v_name || ' has been cancelled.'
    when 'rejected' then v_name || ' was not accepted. Contact Oasis support for details.'
  end;
  if v_text is not null then
    perform public.add_buyer_inbox_message_v1(new.company_id, 'order_' || v_stage, v_text);
  end if;
  return null;
exception when others then
  -- An inbox row must never stop an order from moving.
  raise warning 'buyer inbox row not written for order %: %', new.id, sqlerrm;
  return null;
end $$;

create or replace function public.buyer_inbox_on_support_reply_v1()
returns trigger language plpgsql security definer set search_path to ''
as $$
begin
  perform public.add_buyer_inbox_message_v1(new.company_id, 'support_reply',
    'Oasis replied to your support request. Open it in your communication log to read the reply.');
  return null;
exception when others then
  raise warning 'buyer inbox row not written for support message %: %', new.id, sqlerrm;
  return null;
end $$;

create or replace function public.buyer_inbox_on_support_closed_v1()
returns trigger language plpgsql security definer set search_path to ''
as $$
begin
  perform public.add_buyer_inbox_message_v1(new.company_id, 'support_closed', 'Your support request has been closed.');
  return null;
exception when others then
  raise warning 'buyer inbox row not written for support ticket %: %', new.id, sqlerrm;
  return null;
end $$;

drop trigger if exists orders_buyer_inbox_stage_au on public.orders;
create trigger orders_buyer_inbox_stage_au after update of status on public.orders
  for each row when (new.status is distinct from old.status)
  execute function public.buyer_inbox_on_order_stage_v1();

drop trigger if exists support_messages_buyer_inbox_ai on public.support_ticket_messages;
create trigger support_messages_buyer_inbox_ai after insert on public.support_ticket_messages
  for each row when (new.author_kind = 'staff')
  execute function public.buyer_inbox_on_support_reply_v1();

drop trigger if exists support_tickets_buyer_inbox_closed_au on public.support_tickets;
create trigger support_tickets_buyer_inbox_closed_au after update of status on public.support_tickets
  for each row when (lower(coalesce(new.status, '')) in ('resolved', 'closed')
    and lower(coalesce(old.status, '')) not in ('resolved', 'closed'))
  execute function public.buyer_inbox_on_support_closed_v1();

revoke all on function public.customer_order_stage_v1(text) from public, anon, authenticated;
revoke all on function public.add_buyer_inbox_message_v1(uuid, text, text) from public, anon, authenticated;
revoke all on function public.buyer_inbox_on_order_stage_v1() from public, anon, authenticated;
revoke all on function public.buyer_inbox_on_support_reply_v1() from public, anon, authenticated;
revoke all on function public.buyer_inbox_on_support_closed_v1() from public, anon, authenticated;
