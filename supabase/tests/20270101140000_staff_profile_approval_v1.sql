-- Contract for migration 20270101140000_staff_profile_approval_v1.sql.
begin;
select plan(3);

insert into auth.users (id, email) values
  ('a2000000-0000-4000-8000-000000000001', 'tv-probe@oasis.test'),
  ('a2000000-0000-4000-8000-000000000002', 'owner-probe@oasis.test'),
  ('a2000000-0000-4000-8000-000000000003', 'contributor-probe@oasis.test');
insert into public.users (id, email, full_name, role, is_active)
values
  ('a2000000-0000-4000-8000-000000000001', 'tv-probe@oasis.test', 'TV probe', 'tv_display', true),
  ('a2000000-0000-4000-8000-000000000002', 'owner-probe@oasis.test', 'Owner probe', 'owner', true),
  ('a2000000-0000-4000-8000-000000000003', 'contributor-probe@oasis.test', 'Contributor probe', 'catalogue_contributor', true)
on conflict (id) do update set role = excluded.role, is_active = true;

select is(
  (select status || ':' || is_approved::text from public.profiles where id = 'a2000000-0000-4000-8000-000000000001'),
  'approved:true',
  'a TV account gets an approved profile'
);

select is(
  (select status || ':' || is_approved::text from public.profiles where id = 'a2000000-0000-4000-8000-000000000002'),
  'approved:true',
  'an owner account gets an approved profile'
);

select is(
  (select coalesce(max(status), 'none') from public.profiles
    where id = 'a2000000-0000-4000-8000-000000000003' and status = 'approved'),
  'none',
  'a catalogue contributor is not approved by this path'
);

select * from finish();
rollback;
