-- Contract for migration 20261231140000_buyer_order_submitted_notices_v1.sql.
begin;
select plan(5);

select throws_ok($$select public.set_staff_order_alerts_v1('+919000000001', true)$$, '42501', 'STAFF_ALERT_FORBIDDEN',
  'non-admin cannot opt anyone in');

insert into public.staff_alert_recipients (display_name, phone_e164) values ('Sales','+919000000001');
insert into public.staff_alert_recipients (display_name, phone_e164, order_alerts) values ('Head','+919000000002', true);
insert into public.companies (id, business_name, status) values ('9f7a0000-0000-0000-0000-000000000010', 'Notice Co', 'active');

-- Fire only this trigger: the other order guards need a full checkout and are covered elsewhere.
alter table public.orders disable trigger user;
alter table public.orders enable trigger orders_submitted_notices_ai;
insert into public.orders (id, company_id, order_number, order_origin, tracking_token, status)
values ('9f7a0000-0000-0000-0000-000000000020', '9f7a0000-0000-0000-0000-000000000010', 'NT-1', 'CUSTOMER_APP', 'nt-1', 'submitted'),
       ('9f7a0000-0000-0000-0000-000000000021', '9f7a0000-0000-0000-0000-000000000010', 'NT-2', 'MANUAL', 'nt-2', 'submitted');
alter table public.orders enable trigger user;

select is((select count(*) from public.staff_alert_outbox), 1::bigint, 'one alert: only the app order, only the opted-in person');
select is((select customer_label from public.staff_alert_outbox), 'NT-1 from Notice Co', 'alert names the order and buyer');
select is((select kind from public.claim_staff_alerts_v1()), 'new_order', 'the sender can claim it');
select is(public.enqueue_unclaimed_staff_alerts_v1(), 0, 'order alerts do not enter the message escalation');

select * from finish();
rollback;
