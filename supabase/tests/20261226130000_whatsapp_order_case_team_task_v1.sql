begin;
-- SQL contract for migration 20261226130000_whatsapp_order_case_team_task_v1.sql
select plan(16);
select set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);

insert into public.companies (id, business_name, phone, status) values
  ('c9130000-0000-4000-8000-000000000001', 'Task Traders', '9391300001', 'active');
insert into public.whatsapp_contacts (id, phone_number) values
  ('c9130000-0000-4000-8000-000000000011', '919391300001'),
  ('c9130000-0000-4000-8000-000000000012', '919391300002');
insert into public.whatsapp_message_packets (id, contact_id, stitched_content, first_message_at, last_message_at)
select ('c9130000-0000-4000-8000-00000000002' || n)::uuid,
  case when n = 2 then 'c9130000-0000-4000-8000-000000000012' else 'c9130000-0000-4000-8000-000000000011' end::uuid,
  '{}'::jsonb, now() at time zone 'UTC' - interval '2 hours', now() at time zone 'UTC' - interval '2 hours'
from generate_series(1, 5) n;
insert into public.whatsapp_messages (packet_id, contact_id, provider, direction, content) values
  ('c9130000-0000-4000-8000-000000000025', 'c9130000-0000-4000-8000-000000000011', 'click2api', 'inbound', 'hello');
insert into public.whatsapp_communication_cases (id, packet_id, case_type, status, rule_version) values
  ('c9130000-0000-4000-8000-000000000031', 'c9130000-0000-4000-8000-000000000021', 'ORDER', 'NEEDS_IDENTITY', 't'),
  ('c9130000-0000-4000-8000-000000000032', 'c9130000-0000-4000-8000-000000000022', 'ORDER', 'NEEDS_IDENTITY', 't'),
  ('c9130000-0000-4000-8000-000000000033', 'c9130000-0000-4000-8000-000000000023', 'ENQUIRY', 'OPEN', 't'),
  ('c9130000-0000-4000-8000-000000000034', 'c9130000-0000-4000-8000-000000000024', 'ORDER', 'NEEDS_IDENTITY', 't');

select ok(public.whatsapp_attach_recognised_customer_v1('c9130000-0000-4000-8000-000000000031', 'c9130000-0000-4000-8000-000000000011'),
  'a recognised sender is attached');
select is((select status || ' ' || company_id::text from public.whatsapp_communication_cases where id = 'c9130000-0000-4000-8000-000000000031'),
  'OPEN c9130000-0000-4000-8000-000000000001', 'the case no longer waits for an identity');
select is((select resolution_status || ' ' || display_label from public.whatsapp_case_identities
    where case_id = 'c9130000-0000-4000-8000-000000000031' and identity_role = 'COMMERCIAL_CUSTOMER'),
  'SUGGESTED Task Traders', 'it is a suggestion, not a confirmation');
select ok(not public.whatsapp_attach_recognised_customer_v1('c9130000-0000-4000-8000-000000000032', 'c9130000-0000-4000-8000-000000000012'),
  'an unknown sender is not attached');
select is((select status from public.whatsapp_communication_cases where id = 'c9130000-0000-4000-8000-000000000032'),
  'NEEDS_IDENTITY', 'and the case still waits for an identity');

insert into public.whatsapp_case_identities (case_id, identity_role, party_type, display_label, resolution_status)
values ('c9130000-0000-4000-8000-000000000034', 'COMMERCIAL_CUSTOMER', 'COMPANY', 'Someone else', 'REJECTED');
select ok(not public.whatsapp_attach_recognised_customer_v1('c9130000-0000-4000-8000-000000000034', 'c9130000-0000-4000-8000-000000000011'),
  'an identity a person already decided on is left alone');

select ok(public.whatsapp_ensure_order_case_task_v1('c9130000-0000-4000-8000-000000000031'), 'an order gets a task');
select ok(not public.whatsapp_ensure_order_case_task_v1('c9130000-0000-4000-8000-000000000031'), 'but only one while it is open');
select is((select department || ' ' || status || ' ' || (due_at between now() + interval '3 hours 59 minutes' and now() + interval '4 hours 1 minute')::text
    from public.whatsapp_case_department_tasks where case_id = 'c9130000-0000-4000-8000-000000000031'),
  'SALES OPEN true', 'it belongs to Sales and is due in 4 hours');
update public.whatsapp_case_department_tasks set status = 'CANCELLED' where case_id = 'c9130000-0000-4000-8000-000000000031';
select ok(public.whatsapp_ensure_order_case_task_v1('c9130000-0000-4000-8000-000000000031'),
  'a new message after the task was finished opens the next one');
select ok(not public.whatsapp_ensure_order_case_task_v1('c9130000-0000-4000-8000-000000000033'), 'an enquiry is not an order');
update public.whatsapp_communication_cases set status = 'CLOSED', closed_at = now() where id = 'c9130000-0000-4000-8000-000000000032';
select ok(not public.whatsapp_ensure_order_case_task_v1('c9130000-0000-4000-8000-000000000032'), 'a closed order gets none');

select is((select count(*)::int from public.whatsapp_case_department_tasks t join public.whatsapp_communication_cases c on c.id = t.case_id
    where c.packet_id = 'c9130000-0000-4000-8000-000000000025'), 0, 'an unread message starts without a task');
select ok((public.whatsapp_materialize_stale_packet_case_failover(600, 1000) ->> 'cases_created')::int >= 1, 'the fallback case is created');
select is((select t.department || ' ' || t.status || ' ' || (t.due_at = c.next_action_due_at)::text
    from public.whatsapp_case_department_tasks t join public.whatsapp_communication_cases c on c.id = t.case_id
    where c.packet_id = 'c9130000-0000-4000-8000-000000000025'), 'OPERATIONS OPEN true', 'with a task for Operations');

select ok(not has_function_privilege('authenticated', 'public.whatsapp_ensure_order_case_task_v1(uuid)', 'execute')
  and not has_function_privilege('authenticated', 'public.whatsapp_attach_recognised_customer_v1(uuid,uuid)', 'execute')
  and not has_function_privilege('anon', 'public.whatsapp_ensure_order_case_task_v1(uuid)', 'execute'),
  'neither helper can be called from an app');

select * from finish();
rollback;
