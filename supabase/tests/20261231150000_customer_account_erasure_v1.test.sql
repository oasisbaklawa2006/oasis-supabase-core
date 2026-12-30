-- Contract for migration 20261231150000_customer_account_erasure_v1.sql.
begin;
select plan(9);

set local session_replication_role = replica;
insert into auth.users (id, email, phone) values
  ('9f7b0000-0000-0000-0000-000000000001', 'erase-admin@test.invalid', null),
  ('9f7b0000-0000-0000-0000-000000000002', 'erase-buyer@test.invalid', '919800000002');
insert into public.users (id, role, name, is_active) values
  ('9f7b0000-0000-0000-0000-000000000001', 'SUPER_ADMIN', 'Admin', true);
insert into public.companies (id, business_name, status) values ('9f7b0000-0000-0000-0000-000000000010', 'Erase Co', 'active');
insert into public.profiles (id, company_id, full_name, email, mobile_number, role, is_approved, status) values
  ('9f7b0000-0000-0000-0000-000000000001', null, 'Admin', null, null, 'SUPER_ADMIN', true, 'approved'),
  ('9f7b0000-0000-0000-0000-000000000002', '9f7b0000-0000-0000-0000-000000000010', 'Asha', 'erase-buyer@test.invalid',
   '9800000002', 'B2B_BUYER', true, 'approved');
insert into public.orders (id, company_id, order_number, order_origin, tracking_token, status)
values ('9f7b0000-0000-0000-0000-000000000020', '9f7b0000-0000-0000-0000-000000000010', 'ER-1', 'MANUAL', 'er-1', 'closed');
insert into public.customer_account_deletion_requests (id, user_id, company_id, reason)
values ('9f7b0000-0000-0000-0000-000000000030', '9f7b0000-0000-0000-0000-000000000002',
  '9f7b0000-0000-0000-0000-000000000010', 'Call me on 9800000002');
set local session_replication_role = default;

select set_config('request.jwt.claims', '{"sub":"9f7b0000-0000-0000-0000-000000000002","role":"authenticated"}', true);
set local role authenticated;
select throws_ok($$select * from public.erase_customer_account_v1('9f7b0000-0000-0000-0000-000000000030')$$,
  '42501', 'ACCOUNT_DELETION_ADMIN_REQUIRED', 'a buyer cannot erase an account');
reset role;

select set_config('request.jwt.claims', '{"sub":"9f7b0000-0000-0000-0000-000000000001","role":"authenticated","aal":"aal2"}', true);
set local role authenticated;
select is((select status from public.erase_customer_account_v1('9f7b0000-0000-0000-0000-000000000030')), 'completed',
  'an administrator carries out the request');
select throws_ok($$select * from public.erase_customer_account_v1('9f7b0000-0000-0000-0000-000000000030')$$,
  '55000', 'ACCOUNT_DELETION_REQUEST_CLOSED', 'and only once');
reset role;

select ok((select email is null and phone is null and banned_until > now() from auth.users
  where id = '9f7b0000-0000-0000-0000-000000000002'), 'the login is closed and holds no contact details');
select ok((select full_name = 'Deleted account' and email is null and mobile_number is null from public.profiles
  where id = '9f7b0000-0000-0000-0000-000000000002'), 'the profile holds no personal details');
select is((select is_approved from public.profiles where id = '9f7b0000-0000-0000-0000-000000000002'), false,
  'and is no longer an approved buyer');
select ok((select reason is null from public.customer_account_deletion_requests
  where id = '9f7b0000-0000-0000-0000-000000000030'), 'free text the buyer typed is removed');
select is((select count(*) from public.orders where company_id = '9f7b0000-0000-0000-0000-000000000010'), 1::bigint,
  'orders are kept');
select is((select count(*) from public.audit_logs where action_type = 'CUSTOMER_ACCOUNT_ERASED'), 1::bigint,
  'the erasure is audited');

select * from finish();
rollback;
