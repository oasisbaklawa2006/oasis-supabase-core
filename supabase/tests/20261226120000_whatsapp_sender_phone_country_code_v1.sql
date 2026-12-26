begin;
-- SQL contract for migration 20261226120000_whatsapp_sender_phone_country_code_v1.sql
select plan(12);
select set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);

insert into public.companies (id, business_name, gst_number, phone, status) values
  ('c9120000-0000-4000-8000-000000000001', 'Ten Digit Traders', '29AAAAA9120A1Z1', '9391200001', 'active'),
  ('c9120000-0000-4000-8000-000000000002', 'Leading Zero Traders', '29AAAAA9120A2Z2', '0 93912-00002', 'active'),
  ('c9120000-0000-4000-8000-000000000003', 'Shared Number One', '29AAAAA9120A3Z3', '9391200003', 'active'),
  ('c9120000-0000-4000-8000-000000000004', 'Shared Number Two', '29AAAAA9120A4Z4', '919391200003', 'active'),
  ('c9120000-0000-4000-8000-000000000005', 'Closed Traders', '29AAAAA9120A5Z5', '9391200005', 'inactive'),
  ('c9120000-0000-4000-8000-000000000006', 'Address Number Traders', '29AAAAA9120A6Z6', null, 'active');
insert into public.delivery_addresses (id, company_id, label, street_address, city, state, pincode, contact_phone, is_default) values
  ('c9120000-0000-4000-8000-000000000016', 'c9120000-0000-4000-8000-000000000006', 'Main', '1 Test Lane', 'Delhi', 'Delhi', '110001', '9391200006', true);
insert into auth.users (id, email) values ('c9120000-0000-4000-8000-000000000021', 'wa912-staff@example.test');
insert into public.users (id, email, full_name, role, phone) values
  ('c9120000-0000-4000-8000-000000000021', 'wa912-staff@example.test', 'WA912 Staff', 'SALES_EXECUTIVE', '9391200007');
insert into public.whatsapp_contacts (id, phone_number) values
  ('c9120000-0000-4000-8000-000000000031', '919391200001'),
  ('c9120000-0000-4000-8000-000000000032', '919391200002'),
  ('c9120000-0000-4000-8000-000000000033', '919391200003'),
  ('c9120000-0000-4000-8000-000000000035', '919391200005'),
  ('c9120000-0000-4000-8000-000000000036', '919391200006'),
  ('c9120000-0000-4000-8000-000000000037', '919391200007'),
  ('c9120000-0000-4000-8000-000000000038', '449391200001');

create function pg_temp.r(p_contact uuid) returns text language sql as
$$ select resolution_status || ' ' || match_method || ' ' || coalesce(business_name, '-')
   from public.whatsapp_resolve_governed_customer(p_contact, '{}'::jsonb) $$;

select is(pg_temp.r('c9120000-0000-4000-8000-000000000031'), 'RESOLVED EXACT_PHONE_MATCH Ten Digit Traders',
  'a customer saved with 10 digits is recognised');
select is(pg_temp.r('c9120000-0000-4000-8000-000000000032'), 'RESOLVED EXACT_PHONE_MATCH Leading Zero Traders',
  'a customer saved with a leading 0 and punctuation is recognised');
select is(pg_temp.r('c9120000-0000-4000-8000-000000000033'), 'AMBIGUOUS MULTIPLE_PHONE_MATCHES -',
  'one number on two customers is never decided');
select is(pg_temp.r('c9120000-0000-4000-8000-000000000035'), 'UNRESOLVED NO_MATCH -',
  'an inactive customer is not matched');
select is(pg_temp.r('c9120000-0000-4000-8000-000000000036'), 'RESOLVED EXACT_PHONE_MATCH Address Number Traders',
  'a delivery contact saved with 10 digits is recognised');
select is(pg_temp.r('c9120000-0000-4000-8000-000000000038'), 'UNRESOLVED NO_MATCH -',
  'a foreign number ending in the same 10 digits is not matched');
select ok(public.whatsapp_contact_is_verified_staff('c9120000-0000-4000-8000-000000000037'),
  'staff saved with 10 digits are recognised as staff');
select is(public.whatsapp_sender_identity_anchor_company_ids('c9120000-0000-4000-8000-000000000031'),
  array['c9120000-0000-4000-8000-000000000001']::uuid[], 'the sender anchor uses the same match');
select is(public.whatsapp_sender_identity_anchor_company_ids('c9120000-0000-4000-8000-000000000037'),
  '{}'::uuid[], 'staff never anchor a customer');
select is((select resolution_status || ' ' || match_method from public.whatsapp_resolve_governed_customer(
    'c9120000-0000-4000-8000-000000000031', '{"gst_number":"29AAAAA9120A2Z2"}'::jsonb)),
  'AMBIGUOUS HELD_FOR_VERIFICATION', 'another customer''s GSTIN is still held');
select ok(not has_function_privilege('authenticated', 'public.whatsapp_resolve_governed_customer(uuid,jsonb)', 'execute'),
  'signed-in users still cannot call the resolver');
select ok(not has_function_privilege('anon', 'public.whatsapp_contact_is_verified_staff(uuid)', 'execute'),
  'anonymous users still cannot call the staff check');

select * from finish();
rollback;
