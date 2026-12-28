-- 20261228100000_staff_alerts_v1
begin;
select plan(14);

select ok(not has_table_privilege('authenticated','public.staff_alert_recipients','SELECT'), 'clients cannot read staff phones');
select ok(not has_function_privilege('authenticated','public.claim_staff_alerts_v1(integer)','EXECUTE'), 'clients cannot claim alerts');
select throws_ok($$select public.set_staff_alert_recipient_v1('x','+919000000001')$$,'42501','STAFF_ALERT_FORBIDDEN','non-admin cannot add a recipient');

insert into public.whatsapp_inbound_messages (sender_phone, message_body) values ('919111111111','before anyone is set up');
select is((select count(*) from public.staff_alert_outbox), 0::bigint, 'no recipients, nothing queued');

insert into public.staff_alert_recipients (display_name, phone_e164) values ('Duty','+919000000001');
insert into public.staff_alert_recipients (display_name, phone_e164, is_manager, duty_from, duty_to)
values ('Manager','+919000000002', true,
  ((now() at time zone 'Asia/Kolkata') + interval '2 hours')::time,
  ((now() at time zone 'Asia/Kolkata') + interval '3 hours')::time);

insert into public.whatsapp_inbound_messages (sender_phone, sender_name, message_body) values ('919111111111','Asha','first');
insert into public.whatsapp_inbound_messages (sender_phone, message_body) values ('919111111111','second');
select is((select count(*) from public.staff_alert_outbox), 1::bigint, 'one alert for a burst, only to the person on duty');
select is((select customer_label from public.staff_alert_outbox), 'Asha (919111111111)', 'alert names the customer');

insert into public.whatsapp_inbound_messages (sender_phone, message_body) values ('9000000001','staff writing in');
select is((select count(*) from public.staff_alert_outbox), 1::bigint, 'staff messages do not alert staff');

create temp table claimed as select * from public.claim_staff_alerts_v1();
select is((select count(*) from claimed), 1::bigint, 'the alert is claimed');
select is((select count(*) from public.claim_staff_alerts_v1()), 0::bigint, 'and not claimed twice');
select ok(not public.complete_staff_alert_v1((select alert_id from claimed), gen_random_uuid(), 'sent'), 'wrong lease is refused');
select ok(public.complete_staff_alert_v1((select alert_id from claimed), (select lease_token from claimed), 'sent', 'wamid.test'), 'right lease completes');

select is(public.enqueue_unclaimed_staff_alerts_v1(), 0, 'no escalation before 15 minutes');
update public.staff_alert_outbox set created_at = now() - interval '16 minutes';
select is(public.enqueue_unclaimed_staff_alerts_v1(), 1, 'unhandled message escalates to the manager');
select is(public.enqueue_unclaimed_staff_alerts_v1(), 0, 'and only once');

select * from finish();
rollback;
