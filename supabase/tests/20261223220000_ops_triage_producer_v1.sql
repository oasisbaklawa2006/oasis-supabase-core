-- Contract test for supabase/migrations/20261223220000_ops_triage_producer_v1.sql
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(38);

-- Fixtures: an admin, two staff owners and a buyer.
insert into auth.users (id, email) values
  ('70000000-0000-4000-8000-000000000001', 'triage-admin@example.test'),
  ('70000000-0000-4000-8000-000000000002', 'triage-sales@example.test'),
  ('70000000-0000-4000-8000-000000000003', 'triage-ops@example.test'),
  ('70000000-0000-4000-8000-000000000004', 'triage-buyer@example.test')
on conflict do nothing;
insert into public.users (id, email, role, is_active) values
  ('70000000-0000-4000-8000-000000000001', 'triage-admin@example.test', 'ADMIN', true),
  ('70000000-0000-4000-8000-000000000002', 'triage-sales@example.test', 'SALES_EXECUTIVE', true),
  ('70000000-0000-4000-8000-000000000003', 'triage-ops@example.test', 'OPERATIONS_MANAGER', true),
  ('70000000-0000-4000-8000-000000000004', 'triage-buyer@example.test', 'BUYER', true)
on conflict (id) do update set role = excluded.role, is_active = excluded.is_active;

insert into public.companies (id, business_name, status, payment_terms, account_manager_id) values
  ('71000000-0000-4000-8000-000000000001', 'Managed Sweets', 'active', 'prepaid', '70000000-0000-4000-8000-000000000002'),
  ('71000000-0000-4000-8000-000000000002', 'Unmanaged Sweets', 'active', 'prepaid', null);

create temporary table triage_clock on commit drop as
  select timestamptz '2027-03-10 18:29:00+00' as before_midnight_ist,
         timestamptz '2027-03-10 18:31:00+00' as after_midnight_ist;

insert into public.orders (id, company_id, status, created_at, admin_promised_date, dispatch_urgency, tracking_token, order_origin) values
  ('72000000-0000-4000-8000-000000000001', '71000000-0000-4000-8000-000000000001', 'manufacturing', '2027-03-01', '2027-03-10', 'standard', 'triage-token-1', 'CUSTOMER_APP'),
  ('72000000-0000-4000-8000-000000000002', '71000000-0000-4000-8000-000000000002', 'packing', '2027-03-01', '2027-03-20', 'panic', 'triage-token-2', 'CUSTOMER_APP'),
  ('72000000-0000-4000-8000-000000000003', '71000000-0000-4000-8000-000000000001', 'delivered', '2027-03-01', '2027-03-05', 'standard', 'triage-token-3', 'CUSTOMER_APP'),
  ('72000000-0000-4000-8000-000000000004', '71000000-0000-4000-8000-000000000001', 'packing', '2026-11-01', '2026-11-05', 'standard', 'triage-token-4', 'CUSTOMER_APP');

insert into public.whatsapp_contacts (id, phone_number, customer_name)
values ('73000000-0000-4000-8000-000000000001', '919700000001', 'Triage Contact');
insert into public.whatsapp_message_packets (id, contact_id, stitched_content, first_message_at, last_message_at)
select ('74000000-0000-4000-8000-00000000000' || n)::uuid, '73000000-0000-4000-8000-000000000001', '{}', '2027-03-08', '2027-03-08'
from generate_series(1, 3) n;
insert into public.whatsapp_communication_cases
  (id, packet_id, case_type, status, accountable_team, next_action, next_action_due_at, source_channel, rule_version, created_at) values
  ('75000000-0000-4000-8000-000000000001', '74000000-0000-4000-8000-000000000001', 'ENQUIRY', 'OPEN', 'SALES', 'Reply', '2027-03-09', 'WHATSAPP', 'v1', '2027-03-08'),
  ('75000000-0000-4000-8000-000000000002', '74000000-0000-4000-8000-000000000002', 'ENQUIRY', 'AWAITING_CUSTOMER', 'SALES', 'Wait', '2027-03-09', 'WHATSAPP', 'v1', '2027-03-08'),
  ('75000000-0000-4000-8000-000000000003', '74000000-0000-4000-8000-000000000003', 'ENQUIRY', 'OPEN', 'SALES', 'Reply', '2027-03-12', 'WHATSAPP', 'v1', '2027-03-08');

select set_config('request.jwt.claims', '{"sub":"70000000-0000-4000-8000-000000000001","role":"authenticated"}', true);
insert into public.support_tickets
  (id, order_id, company_id, issue_type, description, status, assigned_employee_id, sla_resolution_due, escalated_to_hod) values
  ('76000000-0000-4000-8000-000000000001', '72000000-0000-4000-8000-000000000001', '71000000-0000-4000-8000-000000000001',
   'damage', 'late ticket', 'open', '70000000-0000-4000-8000-000000000003', '2027-03-09', true);

-- Privileges.
select ok(not has_function_privilege('anon', 'public.sync_ops_triage_items_v1(integer,timestamptz)', 'execute'), 'anon cannot run the producer');
select ok(not has_function_privilege('authenticated', 'public.sync_ops_triage_items_v1(integer,timestamptz)', 'execute'), 'signed-in users cannot run the producer directly');
select ok(has_function_privilege('service_role', 'public.sync_ops_triage_items_v1(integer,timestamptz)', 'execute'), 'the trusted backend can run the producer');
select ok(not has_function_privilege('anon', 'public.set_ops_triage_team_owner_v1(text,uuid)', 'execute'), 'anon cannot set a team owner');
select ok(not has_function_privilege('anon', 'public.refresh_ops_triage_items_v1()', 'execute'), 'anon cannot refresh');
select ok(not has_function_privilege('anon', 'public.list_ops_triage_team_owners_v1()', 'execute'), 'anon cannot list team owners');
select ok(not has_table_privilege('authenticated', 'public.ops_triage_team_owners', 'select,insert,update,delete'), 'signed-in users have no direct table access');

-- Team owners are set by an admin only, and only to active staff.
select set_config('request.jwt.claims', '{"sub":"70000000-0000-4000-8000-000000000002","role":"authenticated"}', true);
select throws_ok($$select public.set_ops_triage_team_owner_v1('SALES','70000000-0000-4000-8000-000000000002')$$, '42501', 'TRIAGE_FORBIDDEN', 'a sales user cannot set a team owner');
select throws_ok($$select public.refresh_ops_triage_items_v1()$$, '42501', 'TRIAGE_FORBIDDEN', 'a sales user cannot refresh');
select throws_ok($$select * from public.list_ops_triage_team_owners_v1()$$, '42501', 'TRIAGE_FORBIDDEN', 'a sales user cannot list team owners');
select set_config('request.jwt.claims', '{"sub":"70000000-0000-4000-8000-000000000001","role":"authenticated"}', true);
select throws_ok($$select public.set_ops_triage_team_owner_v1('SALES','70000000-0000-4000-8000-000000000004')$$, '22023', 'TRIAGE_OWNER_INVALID', 'a buyer cannot own a team');
select throws_ok($$select public.set_ops_triage_team_owner_v1('MARKETING','70000000-0000-4000-8000-000000000003')$$, '22023', 'TRIAGE_TEAM_INVALID', 'an unknown team is refused');

-- With no team owners, only records that name their own owner become items.
create temporary table triage_run on commit drop as
  select public.sync_ops_triage_items_v1(30, before_midnight_ist) as r from triage_clock;
select is((select r->>'opened' from triage_run), '1', 'only the ticket names an owner and is late');
select is((select r->'unowned'->>'SALES' from triage_run), '1', 'the unowned late case is reported, not dropped silently');
select is((select r->'unowned'->>'OPERATIONS' from triage_run), '1', 'the unowned panic order is reported');
select results_eq(
  $$select owner_id, hard_stop from public.ops_triage_items where source_key = 'support_ticket:76000000-0000-4000-8000-000000000001'$$,
  $$values ('70000000-0000-4000-8000-000000000003'::uuid, true)$$, 'an escalated late ticket goes to its employee and cannot be snoozed');

select lives_ok($$select public.set_ops_triage_team_owner_v1('SALES','70000000-0000-4000-8000-000000000002')$$, 'admin sets the sales owner');
select lives_ok($$select public.set_ops_triage_team_owner_v1('OPERATIONS','70000000-0000-4000-8000-000000000003')$$, 'admin sets the operations owner');
select is((select owner_id from public.list_ops_triage_team_owners_v1() where team = 'SALES'), '70000000-0000-4000-8000-000000000002'::uuid, 'admin reads the sales owner back');
select is((select count(*) from public.list_ops_triage_team_owners_v1()), 5::bigint, 'every team is listed, set or not');

truncate triage_run;
insert into triage_run select public.sync_ops_triage_items_v1(30, before_midnight_ist) from triage_clock;
select is((select r->>'opened' from triage_run), '2', 'the case and the panic order open');
select is((select r->>'older_not_opened' from triage_run), '1', 'an order late for months is counted, not opened');
select is((select hard_stop from public.ops_triage_items where source_key = 'order:72000000-0000-4000-8000-000000000002'), true, 'a panic order cannot be snoozed');
select is((select count(*) from public.ops_triage_items where source_key like 'order:72000000%'), 1::bigint, 'an order promised for today is not late before midnight in India');
select is((select count(*) from public.ops_triage_items where source_key like 'wa_case:75000000%'), 1::bigint, 'waiting on the customer and not-yet-due cases stay out');

truncate triage_run;
insert into triage_run select public.sync_ops_triage_items_v1(30, after_midnight_ist) from triage_clock;
select is((select r->>'opened' from triage_run), '1', 'the promised order becomes late at midnight in India');
select is((select owner_id from public.ops_triage_items where source_key = 'order:72000000-0000-4000-8000-000000000001'), '70000000-0000-4000-8000-000000000002'::uuid, 'a late order goes to the account manager first');

truncate triage_run;
insert into triage_run select public.sync_ops_triage_items_v1(30, after_midnight_ist) from triage_clock;
select is((select (r->>'opened')::int + (r->>'reopened')::int + (r->>'updated')::int + (r->>'resolved')::int from triage_run), 0, 'running again changes nothing');

-- An item snoozed by its owner resolves when its source is done, and returns without the old snooze.
insert into public.ops_triage_snoozes (item_id, actor_id, snoozed_at, snoozed_until)
select id, owner_id, now(), now() + interval '1 hour' from public.ops_triage_items where source_key = 'order:72000000-0000-4000-8000-000000000001';
update public.orders set status = 'packed_ready' where id = '72000000-0000-4000-8000-000000000001';
delete from public.support_tickets where id = '76000000-0000-4000-8000-000000000001';
truncate triage_run;
insert into triage_run select public.sync_ops_triage_items_v1(30, after_midnight_ist) from triage_clock;
select is((select r->>'resolved' from triage_run), '1', 'only the finished ticket resolves; the late order is still late');
update public.orders set admin_promised_date = '2027-03-30' where id = '72000000-0000-4000-8000-000000000001';
select is((select public.sync_ops_triage_items_v1(30, after_midnight_ist)->>'resolved' from triage_clock), '1', 'a new promise date resolves the order item');
update public.orders set admin_promised_date = '2027-03-09' where id = '72000000-0000-4000-8000-000000000001';
select is((select public.sync_ops_triage_items_v1(30, after_midnight_ist)->>'reopened' from triage_clock), '1', 'the same item reopens when the order is late again');
select is((select count(*) from public.ops_triage_snoozes), 0::bigint, 'a reopened item does not keep its old snooze');

-- The actor sees exactly their own items through the existing read.
select set_config('request.jwt.claims', '{"sub":"70000000-0000-4000-8000-000000000002","role":"authenticated"}', true);
select is((select count(*) from public.list_my_ops_triage_items_v1()), 2::bigint, 'the sales owner sees the case and the late order');

-- The remaining sources: each opens with its own team and its own hard stop.
select set_config('request.jwt.claims', '{"sub":"70000000-0000-4000-8000-000000000001","role":"authenticated"}', true);
select lives_ok($$select public.set_ops_triage_team_owner_v1('LOGISTICS','70000000-0000-4000-8000-000000000003')$$, 'admin sets the logistics owner');
insert into public.b2b_dispatch_exceptions (id, order_id, exception_type, severity, evidence_ref, correlation_id) values
  ('77000000-0000-4000-8000-000000000001', '72000000-0000-4000-8000-000000000002', 'shipment_blocked', 'S1', 'evidence', 'triage-1'),
  ('77000000-0000-4000-8000-000000000002', '72000000-0000-4000-8000-000000000002', 'shipment_blocked', 'S3', 'evidence', 'triage-2');
insert into public.sales_escalations (id, company_id, escalation_type, reason, severity, created_at) values
  ('78000000-0000-4000-8000-000000000001', '71000000-0000-4000-8000-000000000002', 'missed_follow_up', 'late reply', 'normal', '2027-03-09');
insert into public.production_issues (id, department, issue_type, status, created_at) values
  ('79000000-0000-4000-8000-000000000001', 'baklawa', 'delay', 'open', '2027-03-09');
select public.sync_ops_triage_items_v1(365, after_midnight_ist) from triage_clock;
select results_eq(
  $$select split_part(source_key, ':', 1), owner_id, hard_stop from public.ops_triage_items
    where source_key ~ '^(dispatch_exception|sales_escalation|production_issue):' order by 1$$,
  $$values ('dispatch_exception', '70000000-0000-4000-8000-000000000003'::uuid, true),
           ('production_issue', '70000000-0000-4000-8000-000000000003'::uuid, false),
           ('sales_escalation', '70000000-0000-4000-8000-000000000002'::uuid, false)$$,
  'a blocking dispatch exception, a sales escalation and a production issue each reach their team');
update public.users set is_active = false where id = '70000000-0000-4000-8000-000000000002';
select public.sync_ops_triage_items_v1(365, after_midnight_ist) from triage_clock;
select is((select owner_id from public.ops_triage_items where source_key = 'order:72000000-0000-4000-8000-000000000001'),
  '70000000-0000-4000-8000-000000000003'::uuid, 'when an account manager leaves, the item moves to the team owner');

-- An escalated case stays in the queue while it waits for the customer, and leaves it when it is no longer escalated.
insert into public.whatsapp_message_packets (id, contact_id, stitched_content, first_message_at, last_message_at)
values ('74000000-0000-4000-8000-000000000004', '73000000-0000-4000-8000-000000000001', '{}', '2027-03-08', '2027-03-08');
insert into public.whatsapp_communication_cases
  (id, packet_id, case_type, status, accountability_status, accountable_team, accountable_owner_id, assigned_at, assigned_by,
   next_action, next_action_due_at, source_channel, rule_version, created_at) values
  ('75000000-0000-4000-8000-000000000004', '74000000-0000-4000-8000-000000000004', 'ENQUIRY', 'AWAITING_CUSTOMER', 'ESCALATED', 'OPERATIONS',
   '70000000-0000-4000-8000-000000000003', '2027-03-08', '70000000-0000-4000-8000-000000000001', 'Wait', '2027-03-12', 'WHATSAPP', 'v1', '2027-03-08');
select public.sync_ops_triage_items_v1(30, after_midnight_ist) from triage_clock;
select results_eq(
  $$select owner_id, hard_stop, resolved_at is null from public.ops_triage_items where source_key = 'wa_case:75000000-0000-4000-8000-000000000004'$$,
  $$values ('70000000-0000-4000-8000-000000000003'::uuid, true, true)$$, 'an escalated case waiting on the customer stays in the queue');
update public.whatsapp_communication_cases set accountability_status = 'ASSIGNED' where id = '75000000-0000-4000-8000-000000000004';
select public.sync_ops_triage_items_v1(30, after_midnight_ist) from triage_clock;
select is((select resolved_at is not null from public.ops_triage_items where source_key = 'wa_case:75000000-0000-4000-8000-000000000004'),
  true, 'once it is no longer escalated, waiting on the customer leaves the queue');

select * from finish();
rollback;
