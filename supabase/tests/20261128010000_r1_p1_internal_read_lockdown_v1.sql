-- Contract for 20261128010000_r1_p1_internal_read_lockdown_v1.sql
-- R1 / P1: buyers must not read internal payroll/outbox/RBAC/settings/pricing
-- tables, but keep their own notification inbox. Rolls back entirely.
begin;
select plan(14);

insert into auth.users (id, email) values
  ('a1281000-0000-0000-0000-000000000001', 'r1b-buyer-1@example.test'),
  ('a1281000-0000-0000-0000-000000000002', 'r1b-buyer-2@example.test');

insert into public.users (id, role) values
  ('a1281000-0000-0000-0000-000000000001', 'B2B_BUYER'),
  ('a1281000-0000-0000-0000-000000000002', 'B2B_BUYER'),
  ('a1281000-0000-0000-0000-000000000003', 'SALES_EXECUTIVE');

insert into public.notifications (user_id, type, message) values
  ('a1281000-0000-0000-0000-000000000001', 'r1b_probe', 'r1b-own'),
  ('a1281000-0000-0000-0000-000000000002', 'r1b_probe', 'r1b-other');

-- ---------------------------------------------------------------- catalogue
select is(
  (select count(*)::int from pg_catalog.pg_policies
    where schemaname = 'public'
      and tablename = any (array[
        'commission_payouts','notification_outbox','notifications','permissions',
        'roles','role_permission_map','system_settings','pricing_slabs'])
      and cmd in ('SELECT', 'ALL')
      and coalesce(qual, '') = 'true'),
  0,
  'no internal table has a SELECT policy open to every authenticated caller');

select ok(
  exists (select 1 from pg_catalog.pg_policies
    where schemaname = 'public' and tablename = 'exchange_rates'
      and policyname = 'Authenticated can read exchange_rates'),
  'exchange_rates read (app-wide CurrencyProvider, non-sensitive) is intentionally unchanged');

select ok(
  exists (select 1 from pg_catalog.pg_policies
    where schemaname = 'public' and tablename = 'commission_payouts'
      and policyname = 'commission_payouts_finance_read'
      and position('is_active' in coalesce(qual, '')) > 0),
  'commission_payouts finance read requires an active account');

select ok(
  has_function_privilege('authenticated', 'public.is_tv_display_role_v1(uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.is_tv_display_role_v1(uuid)', 'EXECUTE'),
  'TV helper is authenticated-only');

-- ------------------------------------------------------- buyer: no internal reads
set local role authenticated;
set local request.jwt.claim.role = 'authenticated';
set local request.jwt.claim.sub = 'a1281000-0000-0000-0000-000000000001';

select is((select count(*)::int from public.commission_payouts), 0, 'buyer cannot read commission_payouts');
select is((select count(*)::int from public.notification_outbox), 0, 'buyer cannot read notification_outbox');
select is((select count(*)::int from public.permissions), 0, 'buyer cannot read permissions');
select is((select count(*)::int from public.roles), 0, 'buyer cannot read roles');
select is((select count(*)::int from public.role_permission_map), 0, 'buyer cannot read role_permission_map');
select is((select count(*)::int from public.system_settings), 0, 'buyer cannot read system_settings');
select is((select count(*)::int from public.pricing_slabs), 0, 'buyer cannot read pricing_slabs');

-- ------------------------------------------------- notifications: own rows only
select is(
  (select count(*)::int from public.notifications where message = 'r1b-own'), 1,
  'buyer reads own in-app notification');
select is(
  (select count(*)::int from public.notifications where message = 'r1b-other'), 0,
  'buyer cannot read another user''s notification');

-- ------------------------------------------------------ staff: broad inbox read
set local request.jwt.claim.sub = 'a1281000-0000-0000-0000-000000000003';
select is(
  (select count(*)::int from public.notifications where message in ('r1b-own', 'r1b-other')), 2,
  'internal staff can read notifications');

reset role;
select * from finish();
rollback;
