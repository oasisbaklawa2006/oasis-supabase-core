begin;
-- SQL contract for migration 20261231130000_b2b_trader_request_fssai_v1.sql
select plan(10);

insert into auth.users (id, email) values ('c9230000-0000-4000-8000-000000000021', 'b2b923-admin@example.test');
insert into public.users (id, email, full_name, role, is_active) values
  ('c9230000-0000-4000-8000-000000000021', 'b2b923-admin@example.test', 'B2B923 Admin', 'admin', true);
insert into public.whatsapp_contacts (id, phone_number) values
  ('c9230000-0000-4000-8000-000000000031', '919392300001');

select ok(has_function_privilege('anon',
  'public.submit_b2b_access_request_v3(text,text,text,text,text,text,text,text,boolean,boolean,text)', 'execute'),
  'a trader can send the request without signing in');
select throws_ok(
  $$select * from public.submit_b2b_access_request_v3('Trader 923','Asha','asha923@example.test','9392300001',null,null,null,null,true,true,'12345')$$,
  '22023', 'VALIDATION_FAILED: fssai_number must be 14 digits', 'a short FSSAI number is refused');
select lives_ok(
  $$select * from public.submit_b2b_access_request_v3('Trader 923','Asha','asha923@example.test','9392300001',null,null,null,null,true,true,null)$$,
  'FSSAI is optional');
select lives_ok(
  $$select * from public.submit_b2b_access_request_v3('Trader 923','Asha','asha923@example.test','9392300001',null,null,null,null,true,true,'1122 3344 5566 77')$$,
  'a repeat request is accepted');
select is((select fssai_number from public.b2b_applications where contact_email = 'asha923@example.test'),
  '11223344556677', 'the repeat adds the missing licence number');
select * from public.submit_b2b_access_request_v3('Trader 923','Asha','asha923@example.test','9392300001',null,null,null,null,true,true,'99999999999999') \gset
select is((select fssai_number from public.b2b_applications where contact_email = 'asha923@example.test'),
  '11223344556677', 'a repeat never replaces it');
select is((select count(*)::int from public.b2b_applications where contact_email = 'asha923@example.test'),
  1, 'there is one request');

select set_config('request.jwt.claims',
  json_build_object('sub', 'c9230000-0000-4000-8000-000000000021', 'role', 'authenticated', 'aal', 'aal2')::text, true);
select set_config('request.jwt.claim.sub', 'c9230000-0000-4000-8000-000000000021', true);
select lives_ok(
  $$select * from public.approve_b2b_access_request_v2((select id from public.b2b_applications where contact_email='asha923@example.test'), 'TIER_1', null)$$,
  'staff approve the request');
select is((select c.status || ' ' || c.price_tier from public.companies c join public.b2b_applications a on a.resolved_company_id = c.id
  where a.contact_email = 'asha923@example.test'), 'approved TIER_1', 'the customer is approved with the chosen price slab');
select is((select resolution_status || ' ' || coalesce(business_name, '-')
  from public.whatsapp_resolve_governed_customer('c9230000-0000-4000-8000-000000000031', '{}'::jsonb)),
  'RESOLVED Trader 923', 'WhatsApp recognises the number');

select * from finish();
rollback;
