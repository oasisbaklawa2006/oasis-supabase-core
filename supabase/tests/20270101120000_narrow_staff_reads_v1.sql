-- Contract for migration 20270101120000_narrow_staff_reads_v1.sql.
begin;
select plan(5);

insert into auth.users (id, email) values
  ('a3000000-0000-4000-8000-000000000001', 'floor-probe@oasis.test'),
  ('a3000000-0000-4000-8000-000000000002', 'finance-probe@oasis.test');
insert into public.users (id, email, full_name, role, is_active)
values
  ('a3000000-0000-4000-8000-000000000001', 'floor-probe@oasis.test', 'Floor probe', 'prod_bakery', true),
  ('a3000000-0000-4000-8000-000000000002', 'finance-probe@oasis.test', 'Finance probe', 'finance_exec', true)
on conflict (id) do update set role = excluded.role, is_active = true;
insert into public.companies (id, business_name)
values ('a3000000-0000-4000-8000-000000000003', 'Read probe company');

set local role authenticated;
set local request.jwt.claim.role = 'authenticated';
set local request.jwt.claim.sub = 'a3000000-0000-4000-8000-000000000001';
set local request.jwt.claims = '{"sub":"a3000000-0000-4000-8000-000000000001","role":"authenticated"}';

select is(
  (select count(*)::int from public.profiles where id <> 'a3000000-0000-4000-8000-000000000001'),
  0, 'the production floor reads no other profile'
);
select is(
  (select count(*)::int from public.companies where id = 'a3000000-0000-4000-8000-000000000003'),
  0, 'the production floor reads no company'
);

set local request.jwt.claim.sub = 'a3000000-0000-4000-8000-000000000002';
set local request.jwt.claims = '{"sub":"a3000000-0000-4000-8000-000000000002","role":"authenticated"}';

select isnt(
  (select count(*)::int from public.profiles where id <> 'a3000000-0000-4000-8000-000000000002'),
  0, 'finance still reads other profiles'
);
select is(
  (select count(*)::int from public.companies where id = 'a3000000-0000-4000-8000-000000000003'),
  1, 'finance still reads companies'
);

reset role;
select ok(
  (select qual not ilike '%PROD_%' and qual ilike '%FINANCE_EXEC%' from pg_policies
    where schemaname = 'public' and tablename = 'product_pricing_rules'
      and policyname = 'Internal staff read product_pricing_rules'),
  'pricing is limited to commercial and management roles'
);

select * from finish();
rollback;
