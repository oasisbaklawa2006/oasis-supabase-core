-- Contract for migration 20270101100000_staff_access_release_fixes_v1.sql.
begin;
select plan(3);

insert into auth.users (id, email) values
  ('a1000000-0000-4000-8000-000000000001', 'hod-probe@oasis.test');
insert into public.users (id, email, full_name, role, is_active)
values ('a1000000-0000-4000-8000-000000000001', 'hod-probe@oasis.test', 'Probe', 'hod_bakery', true)
on conflict (id) do update set role = excluded.role, is_active = true;

select is(
  (select upper(role) || ':' || status from public.profiles where id = 'a1000000-0000-4000-8000-000000000001'),
  'HOD_BAKERY:approved',
  'a provisioned staff member gets an approved profile'
);

select ok(
  (select with_check ilike '%SUPPORT_EXECUTIVE%' and with_check not ilike '%GATE%' from pg_policies
    where schemaname='public' and tablename='companies' and policyname='companies_staff_insert'),
  'support can create companies and gate cannot'
);

select has_trigger('public', 'users', 'trg_ensure_staff_profile', 'staff profile trigger is attached');

select * from finish();
rollback;
