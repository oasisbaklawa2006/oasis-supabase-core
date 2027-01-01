-- Contract for migration 20261223100000 (C-02).
begin;

select plan(52);

-- Fixtures (run as postgres). ...01 super admin, 02 'admin', 03 'ADMIN',
-- 04 gate security, 05 victim staff, 06 soft-deleted, 07 deactivated, 08 buyer.
insert into auth.users (id, email)
select ('c0200000-0000-4000-8000-00000000000' || n)::uuid, 'c02-' || n || '@example.invalid'
from generate_series(1, 9) n;

insert into public.users (id, email, role, is_active, deleted_at)
select ('c0200000-0000-4000-8000-00000000000' || n)::uuid, 'c02-' || n || '@example.invalid', r, a, d
from (values
  (1, 'super_admin', true, null::timestamptz),
  (2, 'admin', true, null),
  (3, 'ADMIN', true, null),
  (4, 'gate_security', true, null),
  (5, 'production_manager', true, null),
  (6, 'production_manager', true, now()),
  (7, 'production_manager', false, null),
  (8, 'b2b_buyer', true, null),
  (9, 'support_executive', true, null)
) v(n, r, a, d);

insert into public.profiles (id, role, full_name)
select id, role, 'c02' from public.users where id::text like 'c0200000-%'
on conflict (id) do update set role = excluded.role, full_name = excluded.full_name;

insert into public.companies (id, business_name) values
  ('c0200000-0000-4000-8000-0000000000c1', 'C02 Co');
insert into public.production_jobs (id, department, status)
values ('c0200000-0000-4000-8000-0000000000f1', 'ARABIC_SWEETS', 'pending');

create function pg_temp.act_as(n int) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object(
    'sub', 'c0200000-0000-4000-8000-00000000000' || n, 'role', 'authenticated')::text, true);
  select set_config('request.jwt.claim.sub', 'c0200000-0000-4000-8000-00000000000' || n, true);
$$;
create function pg_temp.uid(n int) returns uuid language sql as
  $$ select ('c0200000-0000-4000-8000-00000000000' || n)::uuid $$;
create function pg_temp.affected(q text) returns int language plpgsql as $$
declare c int; begin execute q; get diagnostics c = row_count; return c; end $$;

-- (a) G-01: gate security cannot change authority fields ----------------------
grant execute on function pg_temp.act_as(int), pg_temp.uid(int), pg_temp.affected(text) to authenticated;
set local role authenticated;
select pg_temp.act_as(4);

select throws_ok($$ update public.profiles set role = 'admin' where id = pg_temp.uid(4) $$,
  '42501', 'PROFILE_AUTHORITY_FIELDS_REQUIRE_ADMIN', 'staff cannot change own role');
select throws_ok($$ update public.profiles set credit_limit = 999999 where id = pg_temp.uid(4) $$,
  '42501', 'PROFILE_AUTHORITY_FIELDS_REQUIRE_ADMIN', 'staff cannot change own credit_limit');
select throws_ok($$ update public.profiles set company_id = 'c0200000-0000-4000-8000-0000000000c1' where id = pg_temp.uid(4) $$,
  '42501', 'PROFILE_AUTHORITY_FIELDS_REQUIRE_ADMIN', 'staff cannot change own company_id');
select throws_ok($$ update public.profiles set price_tier = 'platinum' where id = pg_temp.uid(4) $$,
  '42501', 'PROFILE_AUTHORITY_FIELDS_REQUIRE_ADMIN', 'staff cannot change own price_tier');
-- Another person's profile is only visible to roles that may read it, so the
-- column guard is exercised as a support executive.
select pg_temp.act_as(9);
select throws_ok($$ update public.profiles set role = 'admin' where id = pg_temp.uid(8) $$,
  '42501', 'PROFILE_AUTHORITY_FIELDS_REQUIRE_ADMIN', 'staff cannot change another role');
select throws_ok($$ update public.profiles set credit_limit = 1 where id = pg_temp.uid(8) $$,
  '42501', 'PROFILE_AUTHORITY_FIELDS_REQUIRE_ADMIN', 'staff cannot change another credit_limit');
select throws_ok($$ update public.profiles set company_id = 'c0200000-0000-4000-8000-0000000000c1' where id = pg_temp.uid(8) $$,
  '42501', 'PROFILE_AUTHORITY_FIELDS_REQUIRE_ADMIN', 'staff cannot change another company_id');
select pg_temp.act_as(4);
select is(pg_temp.affected($$ delete from public.profiles where id = pg_temp.uid(4) $$), 0,
  'staff cannot delete a profile to re-insert it');
select throws_ok($$ insert into public.profiles (id, role) values (pg_temp.uid(4), 'admin')
  on conflict (id) do update set role = excluded.role $$, '42501', null,
  'staff cannot upsert a privileged profile');
select lives_ok($$ update public.profiles set full_name = 'Gate' where id = pg_temp.uid(4) $$,
  'non-authority profile edits still work for staff');

select pg_temp.act_as(8);
select lives_ok($$ update public.profiles set role = 'admin', credit_limit = 5 where id = pg_temp.uid(8) $$,
  'buyer self-escalation stays a silent no-op');
select is((select upper(role) || ':' || credit_limit from public.profiles where id = pg_temp.uid(8)),
  'B2B_BUYER:0', 'buyer authority fields unchanged');

select pg_temp.act_as(3);
select is(pg_temp.affected($$ update public.profiles set credit_limit = 100 where id = pg_temp.uid(8) $$), 1,
  'admin can change credit_limit');

-- (c) G-04/G-10: both casings pass admin policies ------------------------------
create function pg_temp.admin_writes(tag text) returns void language plpgsql as $$
begin
  if pg_temp.affected(format(
       'update public.companies set business_name = %L where id = %L', tag,
       'c0200000-0000-4000-8000-0000000000c1')) <> 1 then
    raise exception 'companies update filtered by RLS';
  end if;
  insert into public.moq_rules (rule_scope) values ('global');
  insert into public.exchange_rates (base_currency, target_currency, exchange_rate) values ('INR', tag, 1);
  insert into public.pricing_slabs (slab_name) values ('c02-' || tag);
end $$;
grant execute on function pg_temp.admin_writes(text) to authenticated;

select pg_temp.act_as(2);
select lives_ok($$ select pg_temp.admin_writes('low') $$, $$'admin' writes companies/moq/fx/slabs$$);
select pg_temp.act_as(3);
select lives_ok($$ select pg_temp.admin_writes('UPP') $$, $$'ADMIN' writes companies/moq/fx/slabs$$);
select is(public.is_admin(), true, $$is_admin() accepts 'ADMIN'$$);
select pg_temp.act_as(4);
select throws_ok($$ select pg_temp.admin_writes('gate') $$, 'P0001', 'companies update filtered by RLS',
  'non-admin staff cannot update companies');
select throws_ok($$ insert into public.pricing_slabs (slab_name) values ('c02-x') $$, '42501', null,
  'non-admin staff cannot write pricing_slabs');

-- (d) non-admin denied lifecycle RPCs ------------------------------------------
select throws_ok($$ select public.deactivate_staff_v1(pg_temp.uid(5), 'x') $$,
  '42501', 'STAFF_ADMIN_REQUIRED', 'staff denied deactivate_staff_v1');
select throws_ok($$ select public.set_staff_role_v1(pg_temp.uid(4), 'admin') $$,
  '42501', 'STAFF_ADMIN_REQUIRED', 'staff denied set_staff_role_v1');
select pg_temp.act_as(8);
select throws_ok($$ select public.deactivate_staff_v1(pg_temp.uid(5), 'x') $$,
  '42501', 'STAFF_ADMIN_REQUIRED', 'buyer denied deactivate_staff_v1');
select throws_ok($$ select public.set_staff_role_v1(pg_temp.uid(5), 'gate_security') $$,
  '42501', 'STAFF_ADMIN_REQUIRED', 'buyer denied set_staff_role_v1');

-- (b) soft-deleted and deactivated staff --------------------------------------
select pg_temp.act_as(6);
select is(public.get_user_role(auth.uid()), 'DEACTIVATED', 'soft-deleted staff have no role');
select is(public.is_internal_staff(auth.uid()), false, 'soft-deleted staff are not internal staff');
select throws_ok($$ select public.accept_production_job('c0200000-0000-4000-8000-0000000000f1', 'B1', 'c') $$,
  '42501', 'Not authorised', 'soft-deleted staff cannot accept jobs');
select throws_ok($$ select public.start_production_job('c0200000-0000-4000-8000-0000000000f1', 'c') $$,
  '42501', 'Not authorised', 'soft-deleted staff cannot start jobs');
select pg_temp.act_as(7);
select is(public.get_user_role(auth.uid()), 'DEACTIVATED', 'inactive staff have no role');
select throws_ok($$ select public.accept_production_job('c0200000-0000-4000-8000-0000000000f1', 'B1', 'c') $$,
  '42501', 'Not authorised', 'inactive staff cannot accept jobs');
select throws_ok($$ select public.start_production_job('c0200000-0000-4000-8000-0000000000f1', 'c') $$,
  '42501', 'Not authorised', 'inactive staff cannot start jobs');

-- Governed lifecycle -----------------------------------------------------------
select pg_temp.act_as(2);
select throws_ok($$ select public.deactivate_staff_v1(pg_temp.uid(2), 'x') $$,
  '42501', 'CANNOT_DEACTIVATE_SELF', 'no self-deactivation');
select throws_ok($$ select public.deactivate_staff_v1(pg_temp.uid(3), 'x') $$,
  '42501', 'SUPER_ADMIN_REQUIRED_FOR_PRIVILEGED_TARGET', 'admin cannot deactivate an admin');
select throws_ok($$ select public.deactivate_staff_v1(pg_temp.uid(8), 'x') $$,
  '22023', 'TARGET_IS_NOT_STAFF', 'buyers are not deactivated through the staff RPC');
select throws_ok($$ select public.deactivate_staff_v1(pg_temp.uid(5), '  ') $$,
  '22023', 'USER_AND_REASON_REQUIRED', 'reason required');
select throws_ok($$ select public.set_staff_role_v1(pg_temp.uid(4), 'admin') $$,
  '42501', 'SUPER_ADMIN_REQUIRED_FOR_PRIVILEGED_ROLE', 'admin cannot mint admins');
select throws_ok($$ select public.set_staff_role_v1(pg_temp.uid(8), 'gate_security') $$,
  '22023', 'TARGET_IS_NOT_STAFF', 'buyers cannot be promoted');
select throws_ok($$ select public.set_staff_role_v1(pg_temp.uid(4), 'wizard') $$,
  '22023', 'ROLE_NOT_PROVISIONABLE', 'role allowlist enforced');
select is(public.set_staff_role_v1(pg_temp.uid(4), 'Sales_Executive', true, 3.5)->>'role',
  'sales_executive', 'admin sets an ordinary role');
reset role;
select is((select role || ':' || is_sales_executive || ':' || commission_rate_percentage
  from public.users where id = pg_temp.uid(4)), 'sales_executive:true:3.5', 'users row updated');
select is((select role from public.profiles where id = pg_temp.uid(4)), 'SALES_EXECUTIVE', 'profile updated');
select is((select count(*)::int from public.audit_logs
  where action_type = 'STAFF_ROLE_SET' and entity_id = pg_temp.uid(4)::text), 1, 'role change audited');

set local role authenticated;
select pg_temp.act_as(2);
select is(public.deactivate_staff_v1(pg_temp.uid(5), 'left company')->>'changed', 'true', 'admin deactivates staff');
select is(public.deactivate_staff_v1(pg_temp.uid(5), 'again')->>'changed', 'false', 'deactivation is idempotent');
select throws_ok($$ select public.set_staff_role_v1(pg_temp.uid(5), 'gate_security') $$,
  '22023', 'TARGET_IS_DEACTIVATED', 'cannot re-role a deactivated user');

reset role;
select is((select role || ':' || is_active || ':' || (deleted_at is not null) from public.users
  where id = pg_temp.uid(5)), 'deactivated:false:true', 'users row deactivated');
select is((select role || ':' || status || ':' || is_approved from public.profiles where id = pg_temp.uid(5)),
  'DEACTIVATED:rejected:false', 'approval trigger does not revert the profile');
select ok((select banned_until > now() from auth.users where id = pg_temp.uid(5)), 'sign-in banned');
select is((select old_value->>'role' from public.audit_logs
  where action_type = 'STAFF_DEACTIVATED' and entity_id = pg_temp.uid(5)::text),
  'production_manager', 'previous role retained in audit log');

set local role authenticated;
select pg_temp.act_as(5);
select is((select count(*)::int from public.profiles where id <> auth.uid()), 0,
  'deactivated staff cannot read other profiles');

-- Re-provisioning reverses the ban and soft delete.
reset role;
select lives_ok($$ select public.grant_staff_role(pg_temp.uid(5), 'c02-5@example.invalid', 'Back',
  'production_manager', pg_temp.uid(1)) $$, 're-provisioning succeeds');
select ok((select u.is_active and u.deleted_at is null and a.banned_until is null
  from public.users u join auth.users a on a.id = u.id where u.id = pg_temp.uid(5)),
  're-provisioned user is fully restored');
select is((select role || ':' || status from public.profiles where id = pg_temp.uid(5)),
  'PRODUCTION_MANAGER:approved', 're-provisioned profile is restored');

select ok(not has_function_privilege('anon', 'public.deactivate_staff_v1(uuid,text)', 'execute')
  and not has_function_privilege('anon', 'public.set_staff_role_v1(uuid,text,boolean,numeric)', 'execute'),
  'anon cannot execute lifecycle RPCs');

select * from finish();
rollback;
