-- A submitted Buyer app order told nobody: the inbox triggers only watch status changes, and a new order is inserted
-- already 'submitted'. This adds (1) an in-app "received" row for the buyer and (2) a staff WhatsApp alert for people
-- explicitly opted in. Nobody is opted in here, so no alert is queued until an administrator turns it on, after the
-- 'staff_new_order' template is approved and the updated staff-alert-sender is deployed.

alter table public.staff_alert_recipients add column order_alerts boolean not null default false;

alter table public.staff_alert_outbox alter column inbound_message_id drop not null;
alter table public.staff_alert_outbox add column order_id uuid references public.orders(id) on delete cascade;
alter table public.staff_alert_outbox drop constraint staff_alert_outbox_kind_check;
alter table public.staff_alert_outbox add constraint staff_alert_outbox_kind_check
  check (kind in ('new_message', 'unclaimed', 'new_order'));
alter table public.staff_alert_outbox add constraint staff_alert_outbox_source_check
  check (case when kind = 'new_order' then order_id is not null else inbound_message_id is not null end);

create function public.notify_buyer_order_submitted_v1()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  -- Two separate blocks: neither notice may stop the order or the other notice.
  begin
    perform public.add_buyer_inbox_message_v1(new.company_id, 'order_order_received',
      coalesce('Order ' || nullif(btrim(new.order_number), ''), 'Your order') || ' has been received.');
  exception when others then
    raise warning 'buyer inbox row not written for order %: %', new.id, sqlstate;
  end;
  begin
    insert into public.staff_alert_outbox (kind, recipient_id, order_id, customer_label, message_at, dedupe_key)
    select 'new_order', r.id, new.id,
           left(coalesce(nullif(btrim(new.order_number), ''), 'New order') || ' from '
             || coalesce((select nullif(btrim(c.business_name), '') from public.companies c where c.id = new.company_id),
                         'a buyer'), 120),
           statement_timestamp(), 'order:' || r.id || ':' || new.id
    from public.staff_alert_recipients r
    where r.active and r.order_alerts
    on conflict (dedupe_key) do nothing;
  exception when others then
    raise warning 'staff order alert not queued for order %: %', new.id, sqlstate;
  end;
  return null;
end;
$$;

create trigger orders_submitted_notices_ai
after insert on public.orders
for each row when (new.order_origin = 'CUSTOMER_APP' and new.status = 'submitted')
execute function public.notify_buyer_order_submitted_v1();

create function public.set_staff_order_alerts_v1(p_phone_e164 text, p_enabled boolean)
returns boolean language plpgsql security definer set search_path = '' as $$
begin
  if not public.is_ops_triage_admin_v1() then
    raise exception 'STAFF_ALERT_FORBIDDEN' using errcode = '42501';
  end if;
  update public.staff_alert_recipients
     set order_alerts = coalesce(p_enabled, false), set_by = auth.uid(), set_at = statement_timestamp()
   where phone_e164 = p_phone_e164;
  return found;
end;
$$;

revoke all on function public.notify_buyer_order_submitted_v1(), public.set_staff_order_alerts_v1(text, boolean)
  from public, anon, authenticated, service_role;
grant execute on function public.set_staff_order_alerts_v1(text, boolean) to authenticated;

notify pgrst, 'reload schema';
