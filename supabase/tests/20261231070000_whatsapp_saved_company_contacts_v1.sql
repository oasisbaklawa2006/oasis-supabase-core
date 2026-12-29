begin;
-- SQL contract for migration 20261231070000_whatsapp_saved_company_contacts_v1.sql
select plan(10);

insert into public.companies (id, business_name, gst_number, status) values
  ('c9170000-0000-4000-8000-000000000001', 'Saved Contact Traders', '29AAAAA9170A1Z1', 'active');
insert into auth.users (id, email) values
  ('c9170000-0000-4000-8000-000000000021', 'wa917-admin@example.test'),
  ('c9170000-0000-4000-8000-000000000022', 'wa917-buyer@example.test'),
  ('c9170000-0000-4000-8000-000000000023', 'wa917-staff@example.test');
insert into public.users (id, email, full_name, role, phone) values
  ('c9170000-0000-4000-8000-000000000021', 'wa917-admin@example.test', 'WA917 Admin', 'WA917_TEST_TRIAGE', null),
  ('c9170000-0000-4000-8000-000000000022', 'wa917-buyer@example.test', 'WA917 Buyer', 'BUYER', null),
  ('c9170000-0000-4000-8000-000000000023', 'wa917-staff@example.test', 'WA917 Staff', 'SALES_EXECUTIVE', '9391700007');
insert into public.roles (id, role_key, role_name, is_active) values
  ('c9170000-0000-4000-8000-000000000041', 'wa917_test_triage', 'WA917 test triage', true);
insert into public.role_permission_grants (role_key, permission_key, effect) values
  ('wa917_test_triage', 'wa.intake.triage', 'allow');
insert into public.user_role_map (user_id, role_id) values
  ('c9170000-0000-4000-8000-000000000021', 'c9170000-0000-4000-8000-000000000041');
insert into public.whatsapp_contacts (id, phone_number) values
  ('c9170000-0000-4000-8000-000000000031', '919391700001'),
  ('c9170000-0000-4000-8000-000000000037', '919391700007');

create function pg_temp.r() returns text language sql as
$$ select resolution_status || ' ' || coalesce(business_name, '-')
   from public.whatsapp_resolve_governed_customer('c9170000-0000-4000-8000-000000000031', '{}'::jsonb) $$;
create function pg_temp.act(p_user text) returns void language sql as
$$ select set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated', 'aal', 'aal2')::text, true);
   select set_config('request.jwt.claim.sub', p_user, true); $$;

select is(pg_temp.r(), 'UNRESOLVED -', 'an unsaved number is not recognised');

select pg_temp.act('c9170000-0000-4000-8000-000000000022');
select throws_ok(
  $$select public.save_whatsapp_company_contact_v1('c9170000-0000-4000-8000-000000000031','c9170000-0000-4000-8000-000000000001','Asha')$$,
  '42501', null, 'a buyer cannot save a contact');

select pg_temp.act('c9170000-0000-4000-8000-000000000021');
select lives_ok(
  $$select public.save_whatsapp_company_contact_v1('c9170000-0000-4000-8000-000000000031','c9170000-0000-4000-8000-000000000001','Asha')$$,
  'staff with triage permission saves the contact');
select throws_ok(
  $$select public.save_whatsapp_company_contact_v1('c9170000-0000-4000-8000-000000000037','c9170000-0000-4000-8000-000000000001','Own staff')$$,
  '22023', null, 'a staff number cannot become a customer contact');
select is(pg_temp.r(), 'RESOLVED Saved Contact Traders', 'the saved number is recognised next time');
select is((select customer_name::text from public.whatsapp_contacts where id = 'c9170000-0000-4000-8000-000000000031'),
  'Asha', 'the chat carries the saved name');
select is((select count(*)::int from public.whatsapp_sender_commercial_authorizations
  where contact_id = 'c9170000-0000-4000-8000-000000000031'), 0, 'saving opens no prices or balances');
select lives_ok(
  $$select public.remove_whatsapp_company_contact_v1((select id from public.whatsapp_company_contacts
    where company_id = 'c9170000-0000-4000-8000-000000000001' and removed_at is null))$$,
  'a saved contact can be removed');
select is(pg_temp.r(), 'UNRESOLVED -', 'a removed contact is no longer recognised');
select ok(not has_table_privilege('authenticated', 'public.whatsapp_company_contacts', 'select'),
  'the table is reachable only through the functions');

select * from finish();
rollback;
