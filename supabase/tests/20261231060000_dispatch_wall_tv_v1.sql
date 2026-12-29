-- Contract for migration 20261231060000: the Dispatch wall shows waiting orders without money
-- fields, and an unlinked staff record no longer blocks its invitation.
begin;
select plan(15);

insert into auth.users (id, email)
select ('e6000000-0000-4000-8000-00000000000' || n)::uuid, 'wall-' || n || '@example.invalid' from generate_series(1, 4) n;
insert into public.users (id, email, full_name, role, is_active)
select ('e6000000-0000-4000-8000-00000000000' || n)::uuid, 'wall-' || n || '@example.invalid', 'Wall ' || n, r, true
from (values (1, 'super_admin'), (2, 'tv_display'), (3, 'tv_display'), (4, 'b2b_buyer')) v(n, r);
insert into public.tv_devices (auth_user_id, device_label, tv_group) values
  ('e6000000-0000-4000-8000-000000000002', 'Dispatch wall', 'DISPATCH'),
  ('e6000000-0000-4000-8000-000000000003', 'Bakery wall', 'BAKERY');
insert into public.orders (id, order_number, tracking_token, order_origin, requested_dispatch_date, status, sales_order_value) values
  ('e6000000-0000-4000-8000-0000000000b1', 'PGTAP-WALL-1', 'pgtap-wall-1', 'MANUAL', current_date - 2, 'packed_ready', 999),
  ('e6000000-0000-4000-8000-0000000000b2', 'PGTAP-WALL-2', 'pgtap-wall-2', 'MANUAL', current_date + 3, 'manufacturing', 999);

create function pg_temp.act_as(n int) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', 'e6000000-0000-4000-8000-00000000000' || n, 'role', 'authenticated')::text, true);
  select set_config('request.jwt.claim.sub', 'e6000000-0000-4000-8000-00000000000' || n, true);
  select set_config('request.jwt.claim.role', 'authenticated', true);
$$;

select ok(public.is_canonical_tv_group('DISPATCH'), 'Dispatch is a TV group');
select ok(not has_function_privilege('anon', 'public.dispatch_tv_board_v1()', 'EXECUTE'), 'anon cannot read the wall');
select ok(not has_function_privilege('authenticated', 'public.unlinked_staff_record_id(text,uuid)', 'EXECUTE'), 'the lookup is internal');

select pg_temp.act_as(2);
select is((select count(*)::int from jsonb_array_elements(public.dispatch_tv_board_v1()->'orders') o
  where o->>'order_number' like 'PGTAP-WALL-%'), 1, 'only the order waiting to leave is shown');
select ok(public.dispatch_tv_board_v1()::text !~* 'value|payment|advance|price|amount', 'no commercial field is returned');
select is((public.dispatch_tv_board_v1()->>'late')::int, 1, 'a passed dispatch date counts as late');

select pg_temp.act_as(3);
select throws_ok('select public.dispatch_tv_board_v1()', '42501', 'DISPATCH_TV_ROLE_REQUIRED', 'another wall cannot read it');
select pg_temp.act_as(4);
select throws_ok('select public.dispatch_tv_board_v1()', '42501', 'DISPATCH_TV_ROLE_REQUIRED', 'a buyer cannot read it');
select pg_temp.act_as(1);
select lives_ok('select public.dispatch_tv_board_v1()', 'an administrator can read it');

-- an unlinked staff record
insert into public.users (id, email, full_name, role, is_active)
values ('e6000000-0000-4000-8000-0000000000d1', 'wall-new@example.invalid', 'Old record', 'prod_bakery', true);
select lives_ok($$ insert into auth.users (id, email, raw_app_meta_data)
  values ('e6000000-0000-4000-8000-000000000009', 'wall-new@example.invalid', '{"provider":"email"}') $$,
  'the identity can be created although a record holds the email');
select lives_ok($$ select public.grant_staff_role('e6000000-0000-4000-8000-000000000009', 'wall-new@example.invalid',
  'New TV', 'tv_display', 'e6000000-0000-4000-8000-000000000001') $$, 'the role can be granted');
select is((select role from public.users where email = 'wall-new@example.invalid'), 'tv_display', 'the email now belongs to the new identity');
select is((select (not is_active) and deleted_at is not null from public.users where id = 'e6000000-0000-4000-8000-0000000000d1'),
  true, 'the old record is retired, not removed');
select is((select count(*)::int from public.audit_logs where action_type = 'UNLINKED_STAFF_RECORD_RETIRED'), 1, 'the retirement is logged');
select throws_ok($$ select public.grant_staff_role('e6000000-0000-4000-8000-000000000009', 'wall-1@example.invalid',
  'Clash', 'tv_display', 'e6000000-0000-4000-8000-000000000001') $$, '23505', null, 'a record with a sign-in is never retired');

select * from finish();
rollback;
