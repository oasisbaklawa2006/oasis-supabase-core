-- Contract for migration 20261224100300: a reminder appears when a regular customer passes their usual order gap.
begin;
select plan(20);
create function pg_temp.id(n int) returns uuid language sql immutable as $$ select ('d3000000-0000-4000-8000-0000000000' || lpad(n::text, 2, '0'))::uuid $$;
create function pg_temp.act_as(n int) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', pg_temp.id(n), 'role', 'authenticated')::text, true);
  select set_config('request.jwt.claim.sub', pg_temp.id(n)::text, true) $$;
grant execute on all functions in schema pg_temp to authenticated;
set local session_replication_role = replica;
insert into auth.users (id, email) select pg_temp.id(n), 'reorder-' || n || '@example.invalid' from generate_series(1, 4) n;
insert into public.users (id, email, role, is_active) values (pg_temp.id(1), 'reorder-1@example.invalid', 'ADMIN', true), (pg_temp.id(2), 'reorder-2@example.invalid', 'SALES_EXECUTIVE', true),
  (pg_temp.id(3), 'reorder-3@example.invalid', 'SALES_EXECUTIVE', true), (pg_temp.id(4), 'reorder-4@example.invalid', 'GATE_SECURITY', true);
insert into public.companies (id, business_name, status, account_manager_id) values (pg_temp.id(50), 'Regular Late', 'active', pg_temp.id(2)),
  (pg_temp.id(51), 'Regular On Time', 'active', pg_temp.id(2)), (pg_temp.id(52), 'Two Orders', 'active', pg_temp.id(2));
-- Every 10 days, last order 15 days ago; every 30 days, last order 5 days ago; only two orders.
insert into public.orders (company_id, status, order_origin, order_number, tracking_token, created_at)
  select c, 'submitted', 'MANUAL', 'SO-RE-' || row_number() over (), 're-' || row_number() over (), now() - make_interval(days => d)
  from (values (pg_temp.id(50), 35), (pg_temp.id(50), 25), (pg_temp.id(50), 15), (pg_temp.id(51), 65), (pg_temp.id(51), 35), (pg_temp.id(51), 5),
    (pg_temp.id(52), 60), (pg_temp.id(52), 50)) v(c, d);
insert into public.orders (company_id, status, order_origin, order_number, tracking_token, created_at)
  values (pg_temp.id(50), 'cancelled', 'MANUAL', 'SO-RE-X', 're-x', now() - interval '1 day');
set local session_replication_role = default;

select ok(not has_function_privilege('anon', 'public.refresh_reorder_alerts_v1()', 'EXECUTE'), 'anon cannot refresh');
set local role authenticated;
select pg_temp.act_as(4);
select throws_ok($$ select public.refresh_reorder_alerts_v1() $$, '42501', 'REORDER_ROLE_REQUIRED', 'gate staff cannot refresh');
select pg_temp.act_as(1);
select lives_ok($$ select public.refresh_reorder_alerts_v1() $$, 'an admin refreshes');
select is((select string_agg(company_name, ',') from public.list_reorder_alerts_v1() where company_id in (pg_temp.id(50), pg_temp.id(51), pg_temp.id(52))), 'Regular Late', 'only the regular customer who is late appears');
select is((select expected_on from public.list_reorder_alerts_v1() where company_id = pg_temp.id(50)), ((now() - interval '15 days') at time zone 'Asia/Kolkata')::date + 10, 'the date is the last order plus the usual gap');
select is((public.refresh_reorder_alerts_v1() ->> 'opened')::int, 0, 'a second refresh adds nothing');
select pg_temp.act_as(3);
select is((select count(*)::int from public.list_reorder_alerts_v1()), 0, 'another salesperson does not see it');
create temp table a (id uuid);
select pg_temp.act_as(2);
insert into a select alert_id from public.list_reorder_alerts_v1() where company_id = pg_temp.id(50);
select is((select count(*)::int from a), 1, 'their account manager sees it');
select throws_ok($$ select public.update_reorder_alert_v1((select id from a), 'snoozed', null, current_date - 1) $$, '22023', 'REORDER_UPDATE_INVALID', 'a past reminder date is refused');
select is(public.update_reorder_alert_v1((select id from a), 'contacted', 'Will order Monday') ->> 'status', 'contacted', 'the call is recorded');
select pg_temp.act_as(3);
select throws_ok($$ select public.update_reorder_alert_v1((select id from a), 'dismissed') $$, 'P0002', 'REORDER_ALERT_NOT_FOUND', 'another salesperson cannot change it');
select pg_temp.act_as(2);
select is(public.update_reorder_alert_v1((select id from a), 'snoozed', null, current_date + 7) ->> 'status', 'snoozed', 'it can wait');
reset role;
set local session_replication_role = replica;
insert into public.orders (company_id, status, order_origin, order_number, tracking_token) values (pg_temp.id(50), 'submitted', 'MANUAL', 'SO-RE-NEW', 're-new');
set local session_replication_role = default;
set local role authenticated;
select pg_temp.act_as(1);
select is((public.refresh_reorder_alerts_v1() ->> 'converted')::int, 1, 'a new order closes the reminder');
select is((select count(*)::int from public.list_reorder_alerts_v1() where company_id = pg_temp.id(50)), 0, 'it leaves the list');
select throws_ok($$ select public.update_reorder_alert_v1((select id from a), 'contacted') $$, '55000', 'REORDER_ALERT_CLOSED', 'a closed reminder stays closed');
reset role;
select is((select row(status, resolution_notes)::text from public.reorder_alerts where id = (select id from a)), '(converted,"Will order Monday")', 'the note is kept');
select ok(not has_function_privilege('authenticated', 'public.reorder_reminder_role_v1()', 'EXECUTE'), 'the role helper is internal');
set local session_replication_role = replica;
update public.orders set status = 'cancelled' where order_number = 'SO-RE-NEW';
set local session_replication_role = default;
set local role authenticated;
select pg_temp.act_as(1);
select public.refresh_reorder_alerts_v1();
select is((select alert_id from public.list_reorder_alerts_v1() where company_id = pg_temp.id(50)), (select id from a), 'a cancelled replacement order brings the reminder back');
reset role;
set local session_replication_role = replica;
update public.orders set status = 'cancelled' where company_id = pg_temp.id(50) and created_at::date = (now() - interval '15 days')::date;
insert into public.orders (company_id, status, order_origin, order_number, tracking_token, created_at)
  values (pg_temp.id(50), 'submitted', 'MANUAL', 'SO-RE-OLD', 're-old', now() - interval '45 days');
set local session_replication_role = default;
set local role authenticated;
select public.refresh_reorder_alerts_v1();
select is((select count(*)::int from public.list_reorder_alerts_v1() where company_id = pg_temp.id(50)), 1, 'a cancelled last order leaves one reminder, not two');
reset role;
select is((select status from public.reorder_alerts where id = (select id from a)), 'dismissed', 'the reminder for the cancelled order is retired');
select * from finish();
rollback;
