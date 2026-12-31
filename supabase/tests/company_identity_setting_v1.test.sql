-- Contract tests for migration 20261231200000_company_identity_setting_v1.
begin;

select plan(4);

select is(
  (select setting_value ->> 'legal_name' from public.app_settings where setting_key = 'company_identity'),
  'TCF Chocolates & Gifts Pvt. Ltd.',
  'company_identity carries the legal name'
);

select is(
  (select setting_value ->> 'fssai_licence_number' from public.app_settings where setting_key = 'company_identity'),
  '13320007000438',
  'company_identity carries the FSSAI licence number'
);

select is(
  (select setting_value ->> 'gstin' from public.app_settings where setting_key = 'company_identity'),
  '07AAFCT0640R1ZZ',
  'company_identity carries the 15-character GSTIN'
);

select ok(
  exists (
    select 1 from pg_policies
    where schemaname = 'public' and tablename = 'app_settings'
      and cmd = 'SELECT' and 'authenticated' = any (roles)
  ),
  'signed-in apps can read app_settings'
);

select * from finish();
rollback;
