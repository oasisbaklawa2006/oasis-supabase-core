-- Contract test for supabase/migrations/20261231110000_triage_admin_escalations_v1.sql
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(13);

insert into auth.users (id, email) values
  ('7a000000-0000-4000-8000-000000000001', 'esc-admin@example.test'),
  ('7a000000-0000-4000-8000-000000000002', 'esc-sales@example.test'),
  ('7a000000-0000-4000-8000-000000000003', 'esc-support@example.test')
on conflict do nothing;
insert into public.users (id, email, role, is_active) values
  ('7a000000-0000-4000-8000-000000000001', 'esc-admin@example.test', 'SUPER_ADMIN', true),
  ('7a000000-0000-4000-8000-000000000002', 'esc-sales@example.test', 'SALES_EXECUTIVE', true),
  ('7a000000-0000-4000-8000-000000000003', 'esc-support@example.test', 'SUPPORT_EXECUTIVE', true)
on conflict (id) do update set role = excluded.role, is_active = excluded.is_active;

insert into public.companies (id, business_name, status, payment_terms) values
  ('7b000000-0000-4000-8000-000000000001', 'Escalation Sweets', 'active', 'prepaid');
insert into public.orders (id, company_id, status, created_at, admin_promised_date, dispatch_urgency, tracking_token, order_origin) values
  ('7c000000-0000-4000-8000-000000000001', '7b000000-0000-4000-8000-000000000001', 'packing', '2027-03-01', '2027-03-20', 'standard', 'esc-token-1', 'CUSTOMER_APP');

select set_config('request.jwt.claims', '{"sub":"7a000000-0000-4000-8000-000000000001","role":"authenticated"}', true);
insert into public.support_tickets
  (id, order_id, company_id, issue_type, description, status, assigned_employee_id, sla_resolution_due, escalated_to_hod) values
  ('7d000000-0000-4000-8000-000000000001', '7c000000-0000-4000-8000-000000000001', '7b000000-0000-4000-8000-000000000001',
   'damage', 'escalated', 'open', '7a000000-0000-4000-8000-000000000003', '2027-03-09', true),
  ('7d000000-0000-4000-8000-000000000002', '7c000000-0000-4000-8000-000000000001', '7b000000-0000-4000-8000-000000000001',
   'damage', 'late only', 'open', '7a000000-0000-4000-8000-000000000003', '2027-03-09', false);
insert into public.sales_escalations (id, company_id, escalation_type, reason, severity, assigned_to, created_at) values
  ('7e000000-0000-4000-8000-000000000001', '7b000000-0000-4000-8000-000000000001', 'missed_follow_up', 'critical', 'critical',
   '7a000000-0000-4000-8000-000000000002', '2027-03-09'),
  ('7e000000-0000-4000-8000-000000000002', '7b000000-0000-4000-8000-000000000001', 'missed_follow_up', 'normal', 'normal',
   '7a000000-0000-4000-8000-000000000002', '2027-03-09');

create function pg_temp.owner_of(p_key text) returns uuid language sql as
  'select owner_id from public.ops_triage_items where source_key = p_key';
create function pg_temp.sync() returns jsonb language sql as
  $f$select public.sync_ops_triage_items_v1(30, timestamptz '2027-03-10 12:00:00+00')$f$;

-- Without an admin owner nothing changes: the named person keeps the escalation.
select pg_temp.sync();
select is(pg_temp.owner_of('support_ticket:7d000000-0000-4000-8000-000000000001'),
  '7a000000-0000-4000-8000-000000000003'::uuid, 'with no admin owner, the named employee keeps an escalated ticket');

select lives_ok($$select public.set_ops_triage_team_owner_v1('ADMIN','7a000000-0000-4000-8000-000000000001')$$, 'the admin box can be set');
select is((select owner_id from public.list_ops_triage_team_owners_v1() where team = 'ADMIN'),
  '7a000000-0000-4000-8000-000000000001'::uuid, 'the admin owner is read back');
select is((select count(*) from public.list_ops_triage_team_owners_v1()), 6::bigint, 'five departments and admin are listed');
select throws_ok($$select public.set_ops_triage_team_owner_v1('MARKETING','7a000000-0000-4000-8000-000000000001')$$,
  '22023', 'TRIAGE_TEAM_INVALID', 'an unknown team is still refused');

select pg_temp.sync();
select is(pg_temp.owner_of('support_ticket:7d000000-0000-4000-8000-000000000001'),
  '7a000000-0000-4000-8000-000000000001'::uuid, 'an escalated ticket moves to admin');
select is(pg_temp.owner_of('sales_escalation:7e000000-0000-4000-8000-000000000001'),
  '7a000000-0000-4000-8000-000000000001'::uuid, 'a critical sales escalation goes to admin');
select is(pg_temp.owner_of('support_ticket:7d000000-0000-4000-8000-000000000002'),
  '7a000000-0000-4000-8000-000000000003'::uuid, 'a ticket that is only late stays with its employee');
select is(pg_temp.owner_of('sales_escalation:7e000000-0000-4000-8000-000000000002'),
  '7a000000-0000-4000-8000-000000000002'::uuid, 'a normal sales flag stays with its salesperson');

update public.support_tickets set escalated_to_hod = false where id = '7d000000-0000-4000-8000-000000000001';
select pg_temp.sync();
select is(pg_temp.owner_of('support_ticket:7d000000-0000-4000-8000-000000000001'),
  '7a000000-0000-4000-8000-000000000003'::uuid, 'a ticket no longer escalated returns to its employee');

update public.users set is_active = false where id = '7a000000-0000-4000-8000-000000000001';
select pg_temp.sync();
select is(pg_temp.owner_of('sales_escalation:7e000000-0000-4000-8000-000000000001'),
  '7a000000-0000-4000-8000-000000000002'::uuid, 'when the admin owner leaves, the escalation returns to the named person');
select is(pg_temp.owner_of('support_ticket:7d000000-0000-4000-8000-000000000002'),
  '7a000000-0000-4000-8000-000000000003'::uuid, 'other items are unaffected');

select ok(not has_function_privilege('authenticated', 'public.ops_triage_escalated_keys_v1()', 'execute'),
  'signed-in users cannot list escalated records');

select * from finish();
rollback;
