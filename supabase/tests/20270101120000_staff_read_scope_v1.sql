-- Contract for migrations 20270101110000, 20270101120000 and 20270101130000.
begin;
select plan(13);

insert into auth.users (id, email) values
  ('a2000000-0000-4000-8000-000000000001', 'gate-probe@oasis.test'),
  ('a2000000-0000-4000-8000-000000000002', 'sales-probe@oasis.test'),
  ('a2000000-0000-4000-8000-000000000003', 'dispatch-probe@oasis.test'),
  ('a2000000-0000-4000-8000-000000000004', 'ops-probe@oasis.test');
insert into public.users (id, email, full_name, role, is_active) values
  ('a2000000-0000-4000-8000-000000000001', 'gate-probe@oasis.test', 'Gate', 'gate_security', true),
  ('a2000000-0000-4000-8000-000000000002', 'sales-probe@oasis.test', 'Sales', 'sales_executive', true),
  ('a2000000-0000-4000-8000-000000000003', 'dispatch-probe@oasis.test', 'Dispatch', 'dispatch_head', true),
  ('a2000000-0000-4000-8000-000000000004', 'ops-probe@oasis.test', 'Ops', 'operations_manager', true)
on conflict (id) do update set role = excluded.role, is_active = true;
insert into public.companies (id, business_name, account_manager_id) values
  ('c2000000-0000-4000-8000-000000000001', 'Assigned Probe Co', 'a2000000-0000-4000-8000-000000000002'),
  ('c2000000-0000-4000-8000-000000000002', 'Other Probe Co', null);

set local role authenticated;

set local request.jwt.claim.sub = 'a2000000-0000-4000-8000-000000000001';
select is((select count(*) from public.companies where id::text like 'c2000000%'), 0::bigint, 'gate reads no company');
select is((select count(*) from public.profiles where id <> auth.uid()), 0::bigint, 'gate reads no other profile');
select is((select count(*) from public.profiles where id = auth.uid()), 1::bigint, 'gate keeps own profile');
select ok(not public.staff_read_scope_v1('pricing'), 'gate reads no price rules');
select ok(not public.can_write_fulfilment_fields_v1(), 'gate cannot change fulfilment fields');

set local request.jwt.claim.sub = 'a2000000-0000-4000-8000-000000000002';
select is(
  (select string_agg(business_name, ',') from public.companies where id::text like 'c2000000%'),
  'Assigned Probe Co', 'sales reads only the assigned company');
select is((select count(*) from public.profiles where id <> auth.uid()), 0::bigint, 'sales reads no unassigned profile');
select ok(public.staff_read_scope_v1('pricing'), 'sales reads price rules');

set local request.jwt.claim.sub = 'a2000000-0000-4000-8000-000000000003';
select is((select count(*) from public.companies where id::text like 'c2000000%'), 2::bigint, 'dispatch reads every company');
select is((select count(*) from public.profiles where id <> auth.uid()), 0::bigint, 'dispatch reads no other profile');

set local request.jwt.claim.sub = 'a2000000-0000-4000-8000-000000000004';
select ok((select count(*) from public.profiles where id <> auth.uid()) >= 3, 'operations reads other profiles');
select ok(public.can_write_fulfilment_fields_v1(), 'operations can change fulfilment fields');

reset role;
select ok(
  (select bool_and(prosrc like '%trace_assert_role_v1(''gate'')%') from pg_proc
    where pronamespace='public'::regnamespace
      and proname in ('trace_record_gate_scan_v1','trace_legacy_gate_clear_v1')),
  'gate scan and gate clear require the gate action');

select * from finish();
rollback;
