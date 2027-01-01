-- Contract for migration 20270101150000.
begin;
select plan(6);

insert into auth.users (id, email) values
  ('a5000000-0000-4000-8000-000000000001', 'gate-name@oasis.test'),
  ('a5000000-0000-4000-8000-000000000002', 'dispatch-name@oasis.test'),
  ('a5000000-0000-4000-8000-000000000003', 'kitchen-name@oasis.test'),
  ('a5000000-0000-4000-8000-000000000004', 'packing-name@oasis.test');
insert into public.users (id, email, full_name, role, is_active) values
  ('a5000000-0000-4000-8000-000000000001', 'gate-name@oasis.test', 'Gate', 'gate_security', true),
  ('a5000000-0000-4000-8000-000000000002', 'dispatch-name@oasis.test', 'Dispatch', 'dispatch_head', true),
  ('a5000000-0000-4000-8000-000000000003', 'kitchen-name@oasis.test', 'Kitchen', 'hod_bakery', true),
  ('a5000000-0000-4000-8000-000000000004', 'packing-name@oasis.test', 'Packing', 'packing_supervisor', true)
on conflict (id) do update set role = excluded.role, is_active = true;
insert into public.ols_orders_cache (order_number, customer_name) values ('SO-NAME-PROBE', 'Name Probe Co');

set local role authenticated;

set local request.jwt.claim.sub = 'a5000000-0000-4000-8000-000000000001';
select is((select count(*) from public.ols_orders_cache where order_number = 'SO-NAME-PROBE'), 1::bigint, 'gate reads the customer order');
set local request.jwt.claim.sub = 'a5000000-0000-4000-8000-000000000002';
select is((select count(*) from public.ols_orders_cache where order_number = 'SO-NAME-PROBE'), 1::bigint, 'dispatch reads the customer order');
set local request.jwt.claim.sub = 'a5000000-0000-4000-8000-000000000004';
select is((select count(*) from public.ols_orders_cache where order_number = 'SO-NAME-PROBE'), 1::bigint, 'packing reads the customer order');
set local request.jwt.claim.sub = 'a5000000-0000-4000-8000-000000000003';
select is((select count(*) from public.ols_orders_cache where order_number = 'SO-NAME-PROBE'), 0::bigint, 'kitchen reads no customer order');
select ok(not public.trace_customer_rows_readable_v1(), 'kitchen is outside the name scope');

reset role;
select is(
  (select count(*) from pg_policies where schemaname = 'public' and policyname = 'trace_internal_read'
     and tablename in ('ols_orders_cache','ols_cartons','ols_dpl_documents','ols_finance_pi')
     and qual like '%trace_customer_rows_readable_v1%'),
  4::bigint, 'all four Trace tables use the name scope');

select * from finish();
rollback;
