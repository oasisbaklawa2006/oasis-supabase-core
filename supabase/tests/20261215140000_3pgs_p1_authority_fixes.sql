begin;
-- Contract + behavioural tests for 20261215140000_3pgs_p1_authority_fixes. Rollback-only.
select plan(69);

insert into public.users (id, role, is_active) values
  ('99a10000-0000-0000-0000-000000000001', 'OPERATIONS_MANAGER', true),
  ('99a10000-0000-0000-0000-000000000002', 'PRODUCTION_MANAGER', false),
  ('99a10000-0000-0000-0000-000000000003', 'SALES_EXECUTIVE', true),
  ('99a10000-0000-0000-0000-000000000004', 'GATE_SECURITY', true),
  ('99a10000-0000-0000-0000-000000000005', 'B2B_BUYER', true),
  ('99a10000-0000-0000-0000-000000000006', 'STORE_3RD_PARTY', true),
  ('99a10000-0000-0000-0000-000000000007', 'ADMIN', true),
  ('99a10000-0000-0000-0000-000000000008', 'STORE_3RD_PARTY', false),
  ('99a10000-0000-0000-0000-000000000009', 'PACKING_SUPERVISOR', true),
  ('99a10000-0000-0000-0000-000000000010', 'ADMIN', false),
  ('99a10000-0000-0000-0000-000000000011', 'STORE_INCHARGE', true),
  ('99a10000-0000-0000-0000-000000000012', 'SUPER_ADMIN', true),
  ('99a10000-0000-0000-0000-000000000013', 'PRODUCTION_MANAGER', true),
  ('99a10000-0000-0000-0000-000000000014', 'BUYER', true);

-- Counts rows touched by a DML statement run as the current (possibly RLS-restricted) role.
create function pg_temp.dml_rows(p_sql text) returns integer language plpgsql as $$
declare n integer;
begin
  execute p_sql;
  get diagnostics n = row_count;
  return n;
end;
$$;
-- The CI database revokes default PUBLIC execute, so the RLS tests (run as authenticated) need an explicit grant.
revoke all on function pg_temp.dml_rows(text) from public;
grant execute on function pg_temp.dml_rows(text) to authenticated;

-- 1. can_manage_b2b_inventory / can_receive_b2b_inventory require an active user in an allowed role
select is(public.can_manage_b2b_inventory('99a10000-0000-0000-0000-000000000001'), true, 'can_manage_b2b_inventory: active OPERATIONS_MANAGER allowed');
select is(public.can_manage_b2b_inventory('99a10000-0000-0000-0000-000000000002'), false, 'can_manage_b2b_inventory: DEACTIVATED PRODUCTION_MANAGER rejected');
select is(public.can_manage_b2b_inventory('99a10000-0000-0000-0000-000000000008'), false, 'can_manage_b2b_inventory: DEACTIVATED STORE_3RD_PARTY rejected');
select is(public.can_manage_b2b_inventory('99a10000-0000-0000-0000-000000000005'), false, 'can_manage_b2b_inventory: B2B_BUYER rejected');
select is(public.can_manage_b2b_inventory('99a10000-0000-0000-0000-000000000003'), false, 'can_manage_b2b_inventory: SALES_EXECUTIVE rejected');
select is(public.can_receive_b2b_inventory('99a10000-0000-0000-0000-000000000001'), true, 'can_receive_b2b_inventory: active OPERATIONS_MANAGER allowed');
select is(public.can_receive_b2b_inventory('99a10000-0000-0000-0000-000000000002'), false, 'can_receive_b2b_inventory: DEACTIVATED PRODUCTION_MANAGER rejected');
select is(public.can_receive_b2b_inventory('99a10000-0000-0000-0000-000000000008'), false, 'can_receive_b2b_inventory: DEACTIVATED STORE_3RD_PARTY rejected');
select is(public.can_receive_b2b_inventory('99a10000-0000-0000-0000-000000000005'), false, 'can_receive_b2b_inventory: B2B_BUYER rejected');
select is(public.can_receive_b2b_inventory('99a10000-0000-0000-0000-000000000003'), false, 'can_receive_b2b_inventory: SALES_EXECUTIVE rejected');
select is(public.can_manage_b2b_inventory('99a10000-0000-0000-0000-000000000006'), true, 'can_manage_b2b_inventory: active STORE_3RD_PARTY allowed');
-- 2. can_access_b2b_inventory_store: active gates and the assignment branch
select is(public.can_access_b2b_inventory_store('99a10000-0000-0000-0000-000000000007', '3PGS', 'manage'), true, 'store access: active ADMIN allowed');
select is(public.can_access_b2b_inventory_store('99a10000-0000-0000-0000-000000000010', '3PGS', 'manage'), false, 'store access: DEACTIVATED ADMIN rejected');
select is(public.can_access_b2b_inventory_store('99a10000-0000-0000-0000-000000000006', '3PGS', 'manage'), true, 'store access: active STORE_3RD_PARTY allowed on 3PGS');
select is(public.can_access_b2b_inventory_store('99a10000-0000-0000-0000-000000000006', 'B2B_RAW', 'manage'), false, 'store access: STORE_3RD_PARTY not allowed outside 3PGS');
select is(public.can_access_b2b_inventory_store('99a10000-0000-0000-0000-000000000008', '3PGS', 'manage'), false, 'store access: DEACTIVATED STORE_3RD_PARTY rejected');
select is(public.can_access_b2b_inventory_store('99a10000-0000-0000-0000-000000000005', '3PGS', 'manage'), false, 'store access: B2B_BUYER rejected');

insert into public.b2b_inventory_store_assignments (user_id, store_code, authority) values
  ('99a10000-0000-0000-0000-000000000005', '3PGS', 'manage'),
  ('99a10000-0000-0000-0000-000000000002', '3PGS', 'manage'),
  ('99a10000-0000-0000-0000-000000000003', '3PGS', 'manage'),
  ('99a10000-0000-0000-0000-000000000011', '3PGS', 'receive');

select is(public.can_access_b2b_inventory_store('99a10000-0000-0000-0000-000000000005', '3PGS', 'manage'), false, 'assignment branch: B2B_BUYER with a manage row is still rejected (not staff)');
select is(public.can_access_b2b_inventory_store('99a10000-0000-0000-0000-000000000014', '3PGS', 'receive'), false, 'assignment branch: BUYER without a row rejected');
select is(public.can_access_b2b_inventory_store('99a10000-0000-0000-0000-000000000002', '3PGS', 'manage'), false, 'assignment branch: DEACTIVATED staff with a manage row rejected');
select is(public.can_access_b2b_inventory_store('99a10000-0000-0000-0000-000000000003', '3PGS', 'manage'), true, 'assignment branch: active staff with a manage row allowed');
select is(public.can_access_b2b_inventory_store('99a10000-0000-0000-0000-000000000011', '3PGS', 'manage'), false, 'assignment branch: a receive row does not grant manage');
select is(public.can_access_b2b_inventory_store('99a10000-0000-0000-0000-000000000011', '3PGS', 'receive'), true, 'assignment branch: active staff with a receive row allowed to receive');
-- 3. complete_3pgs_order_item: explicit active-role gate
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000003', true);
select throws_ok($$ select public.complete_3pgs_order_item('99b20000-0000-0000-0000-000000000001'::uuid, 1) $$, '42501', 'Not authorised to complete a 3PGS order item', 'complete_3pgs_order_item: SALES_EXECUTIVE rejected');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000004', true);
select throws_ok($$ select public.complete_3pgs_order_item('99b20000-0000-0000-0000-000000000001'::uuid, 1) $$, '42501', 'Not authorised to complete a 3PGS order item', 'complete_3pgs_order_item: GATE_SECURITY rejected');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000005', true);
select throws_ok($$ select public.complete_3pgs_order_item('99b20000-0000-0000-0000-000000000001'::uuid, 1) $$, '42501', 'Not authorised to complete a 3PGS order item', 'complete_3pgs_order_item: B2B_BUYER rejected');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000014', true);
select throws_ok($$ select public.complete_3pgs_order_item('99b20000-0000-0000-0000-000000000001'::uuid, 1) $$, '42501', 'Not authorised to complete a 3PGS order item', 'complete_3pgs_order_item: BUYER rejected');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000002', true);
select throws_ok($$ select public.complete_3pgs_order_item('99b20000-0000-0000-0000-000000000001'::uuid, 1) $$, '42501', 'Not authorised to complete a 3PGS order item', 'complete_3pgs_order_item: DEACTIVATED PRODUCTION_MANAGER rejected');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000008', true);
select throws_ok($$ select public.complete_3pgs_order_item('99b20000-0000-0000-0000-000000000001'::uuid, 1) $$, '42501', 'Not authorised to complete a 3PGS order item', 'complete_3pgs_order_item: DEACTIVATED STORE_3RD_PARTY rejected');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000011', true);
select throws_ok($$ select public.complete_3pgs_order_item('99b20000-0000-0000-0000-000000000001'::uuid, 1) $$, '42501', 'Not authorised to complete a 3PGS order item', 'complete_3pgs_order_item: STORE_INCHARGE (not in the allowed set) rejected');
reset request.jwt.claim.sub;
select throws_ok($$ select public.complete_3pgs_order_item('99b20000-0000-0000-0000-000000000001'::uuid, 1) $$, '42501', 'Not authorised to complete a 3PGS order item', 'complete_3pgs_order_item: unauthenticated caller rejected');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000012', true);
select throws_ok($$ select public.complete_3pgs_order_item('99b20000-0000-0000-0000-000000000001'::uuid, 1) $$, 'P0001', 'Order item 99b20000-0000-0000-0000-000000000001 not found', 'complete_3pgs_order_item: active SUPER_ADMIN passes the gate (fails later on the missing item)');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000007', true);
select throws_ok($$ select public.complete_3pgs_order_item('99b20000-0000-0000-0000-000000000001'::uuid, 1) $$, 'P0001', 'Order item 99b20000-0000-0000-0000-000000000001 not found', 'complete_3pgs_order_item: active ADMIN passes the gate (fails later on the missing item)');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000001', true);
select throws_ok($$ select public.complete_3pgs_order_item('99b20000-0000-0000-0000-000000000001'::uuid, 1) $$, 'P0001', 'Order item 99b20000-0000-0000-0000-000000000001 not found', 'complete_3pgs_order_item: active OPERATIONS_MANAGER passes the gate (fails later on the missing item)');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000013', true);
select throws_ok($$ select public.complete_3pgs_order_item('99b20000-0000-0000-0000-000000000001'::uuid, 1) $$, 'P0001', 'Order item 99b20000-0000-0000-0000-000000000001 not found', 'complete_3pgs_order_item: active PRODUCTION_MANAGER passes the gate (fails later on the missing item)');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000009', true);
select throws_ok($$ select public.complete_3pgs_order_item('99b20000-0000-0000-0000-000000000001'::uuid, 1) $$, 'P0001', 'Order item 99b20000-0000-0000-0000-000000000001 not found', 'complete_3pgs_order_item: active PACKING_SUPERVISOR passes the gate (fails later on the missing item)');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000006', true);
select throws_ok($$ select public.complete_3pgs_order_item('99b20000-0000-0000-0000-000000000001'::uuid, 1) $$, 'P0001', 'Order item 99b20000-0000-0000-0000-000000000001 not found', 'complete_3pgs_order_item: active STORE_3RD_PARTY passes the gate (fails later on the missing item)');
-- 4. book_3pgs_packing_material_requisition: explicit active inventory gate
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000005', true);
select throws_ok($$ select public.book_3pgs_packing_material_requisition('99c30000-0000-0000-0000-000000000001'::uuid, 'X', 1, ' ', 'corr-1') $$, '42501', 'Not authorised to reserve RGS stock', 'book_3pgs_packing_material_requisition: B2B_BUYER rejected');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000014', true);
select throws_ok($$ select public.book_3pgs_packing_material_requisition('99c30000-0000-0000-0000-000000000001'::uuid, 'X', 1, ' ', 'corr-1') $$, '42501', 'Not authorised to reserve RGS stock', 'book_3pgs_packing_material_requisition: BUYER rejected');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000003', true);
select throws_ok($$ select public.book_3pgs_packing_material_requisition('99c30000-0000-0000-0000-000000000001'::uuid, 'X', 1, ' ', 'corr-1') $$, '42501', 'Not authorised to reserve RGS stock', 'book_3pgs_packing_material_requisition: SALES_EXECUTIVE rejected');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000002', true);
select throws_ok($$ select public.book_3pgs_packing_material_requisition('99c30000-0000-0000-0000-000000000001'::uuid, 'X', 1, ' ', 'corr-1') $$, '42501', 'Not authorised to reserve RGS stock', 'book_3pgs_packing_material_requisition: DEACTIVATED PRODUCTION_MANAGER rejected');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000004', true);
select throws_ok($$ select public.book_3pgs_packing_material_requisition('99c30000-0000-0000-0000-000000000001'::uuid, 'X', 1, ' ', 'corr-1') $$, '42501', 'Not authorised to reserve RGS stock', 'book_3pgs_packing_material_requisition: GATE_SECURITY rejected');
reset request.jwt.claim.sub;
select throws_ok($$ select public.book_3pgs_packing_material_requisition('99c30000-0000-0000-0000-000000000001'::uuid, 'X', 1, ' ', 'corr-1') $$, '42501', 'Not authorised to reserve RGS stock', 'book_3pgs_packing_material_requisition: unauthenticated caller rejected');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000001', true);
select throws_ok($$ select public.book_3pgs_packing_material_requisition('99c30000-0000-0000-0000-000000000001'::uuid, 'X', 1, ' ', 'corr-1') $$, 'P0001', 'Requesting department is required for a 3PGS packing-material booking', 'book_3pgs_packing_material_requisition: active OPERATIONS_MANAGER passes the gate');
-- 5. record_b2b_3pgs_inventory_exception inherits the active-aware store gate
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000005', true);
select throws_ok($$ select public.record_b2b_3pgs_inventory_exception('99c30000-0000-0000-0000-000000000001'::uuid, 'X', 'bogus', 'available', 1, 'r', 'c', '[]'::jsonb) $$, '42501', 'Not authorised', 'record_b2b_3pgs_inventory_exception: B2B_BUYER rejected');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000008', true);
select throws_ok($$ select public.record_b2b_3pgs_inventory_exception('99c30000-0000-0000-0000-000000000001'::uuid, 'X', 'bogus', 'available', 1, 'r', 'c', '[]'::jsonb) $$, '42501', 'Not authorised', 'record_b2b_3pgs_inventory_exception: DEACTIVATED STORE_3RD_PARTY rejected');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000010', true);
select throws_ok($$ select public.record_b2b_3pgs_inventory_exception('99c30000-0000-0000-0000-000000000001'::uuid, 'X', 'bogus', 'available', 1, 'r', 'c', '[]'::jsonb) $$, '42501', 'Not authorised', 'record_b2b_3pgs_inventory_exception: DEACTIVATED ADMIN rejected');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000006', true);
select throws_ok($$ select public.record_b2b_3pgs_inventory_exception('99c30000-0000-0000-0000-000000000001'::uuid, 'X', 'bogus', 'available', 1, 'r', 'c', '[]'::jsonb) $$, 'P0001', 'Unsupported 3PGS inventory exception action', 'record_b2b_3pgs_inventory_exception: active STORE_3RD_PARTY passes the gate');
-- 6. b2b_inventory_store_assignments writes (RLS, as the authenticated role)
delete from public.b2b_inventory_store_assignments;
set local role authenticated;
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000001', true);
select lives_ok($$ insert into public.b2b_inventory_store_assignments (user_id, store_code, authority) values ('99a10000-0000-0000-0000-000000000003', '3PGS', 'manage') $$, 'assignments: active OPERATIONS_MANAGER may assign active staff');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000007', true);
select throws_ok($$ insert into public.b2b_inventory_store_assignments (user_id, store_code, authority) values ('99a10000-0000-0000-0000-000000000005', '3PGS', 'manage') $$, '42501', null, 'assignments: ADMIN cannot assign a buyer (assignee must be internal staff)');
select throws_ok($$ insert into public.b2b_inventory_store_assignments (user_id, store_code, authority) values ('99a10000-0000-0000-0000-000000000002', '3PGS', 'manage') $$, '42501', null, 'assignments: ADMIN cannot assign a deactivated user');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000006', true);
select throws_ok($$ insert into public.b2b_inventory_store_assignments (user_id, store_code, authority) values ('99a10000-0000-0000-0000-000000000011', '3PGS', 'receive') $$, '42501', null, 'assignments: STORE_3RD_PARTY (an inventory manager but not an assignment admin) cannot insert');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000011', true);
select throws_ok($$ insert into public.b2b_inventory_store_assignments (user_id, store_code, authority) values ('99a10000-0000-0000-0000-000000000011', '3PGS', 'manage') $$, '42501', null, 'assignments: STORE_INCHARGE cannot self-grant manage');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000005', true);
select throws_ok($$ insert into public.b2b_inventory_store_assignments (user_id, store_code, authority) values ('99a10000-0000-0000-0000-000000000005', '3PGS', 'manage') $$, '42501', null, 'assignments: B2B_BUYER cannot self-grant');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000010', true);
select throws_ok($$ insert into public.b2b_inventory_store_assignments (user_id, store_code, authority) values ('99a10000-0000-0000-0000-000000000003', 'B2B_RAW', 'manage') $$, '42501', null, 'assignments: DEACTIVATED ADMIN cannot insert');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000006', true);
select is(pg_temp.dml_rows($$delete from public.b2b_inventory_store_assignments where user_id = '99a10000-0000-0000-0000-000000000003'$$), 0, 'assignments: STORE_3RD_PARTY cannot delete an assignment');
select is(pg_temp.dml_rows($$update public.b2b_inventory_store_assignments set authority = 'receive' where user_id = '99a10000-0000-0000-0000-000000000003'$$), 0, 'assignments: STORE_3RD_PARTY cannot update an assignment');
select set_config('request.jwt.claim.sub', '99a10000-0000-0000-0000-000000000007', true);
select throws_ok($$ update public.b2b_inventory_store_assignments set user_id = '99a10000-0000-0000-0000-000000000005' where user_id = '99a10000-0000-0000-0000-000000000003' $$, '42501', null, 'assignments: ADMIN cannot re-point an assignment at a buyer');
select is(pg_temp.dml_rows($$update public.b2b_inventory_store_assignments set authority = 'receive' where user_id = '99a10000-0000-0000-0000-000000000003'$$), 1, 'assignments: active ADMIN may update an assignment for active staff');
select is(pg_temp.dml_rows($$delete from public.b2b_inventory_store_assignments where user_id = '99a10000-0000-0000-0000-000000000003'$$), 1, 'assignments: active ADMIN may delete an assignment');
reset role;
-- 7. Contract: grants, volatility and policy surface
select ok(has_function_privilege('authenticated', 'public.can_manage_b2b_inventory(uuid)', 'execute') and not has_function_privilege('anon', 'public.can_manage_b2b_inventory(uuid)', 'execute'), 'can_manage_b2b_inventory: authenticated may execute, anon may not');
select ok(has_function_privilege('authenticated', 'public.can_receive_b2b_inventory(uuid)', 'execute') and not has_function_privilege('anon', 'public.can_receive_b2b_inventory(uuid)', 'execute'), 'can_receive_b2b_inventory: authenticated may execute, anon may not');
select ok(has_function_privilege('authenticated', 'public.can_access_b2b_inventory_store(uuid,text,text)', 'execute') and not has_function_privilege('anon', 'public.can_access_b2b_inventory_store(uuid,text,text)', 'execute'), 'can_access_b2b_inventory_store: authenticated may execute, anon may not');
select ok(has_function_privilege('authenticated', 'public.complete_3pgs_order_item(uuid,integer)', 'execute') and not has_function_privilege('anon', 'public.complete_3pgs_order_item(uuid,integer)', 'execute'), 'complete_3pgs_order_item: authenticated may execute, anon may not');
select ok(has_function_privilege('authenticated', 'public.book_3pgs_packing_material_requisition(uuid,text,numeric,text,text,text)', 'execute') and not has_function_privilege('anon', 'public.book_3pgs_packing_material_requisition(uuid,text,numeric,text,text,text)', 'execute'), 'book_3pgs_packing_material_requisition: authenticated may execute, anon may not');
select ok(has_function_privilege('authenticated', 'public.can_administer_b2b_inventory_assignments(uuid)', 'execute') and not has_function_privilege('anon', 'public.can_administer_b2b_inventory_assignments(uuid)', 'execute'), 'can_administer_b2b_inventory_assignments: authenticated may execute, anon may not');
select is((select provolatile::text from pg_proc where oid = 'public.is_inventory_manage_role(text)'::regprocedure), 'i', 'is_inventory_manage_role stays the unchanged IMMUTABLE role predicate');
select is((select count(*)::int from pg_policy where polrelid = 'public.b2b_inventory_store_assignments'::regclass and polcmd::text = '*'), 0, 'assignments: no catch-all write policy remains');
select is((select count(*)::int from pg_policy where polrelid = 'public.b2b_inventory_store_assignments'::regclass and polcmd::text in ('a','w','d')), 3, 'assignments: exactly one insert, update and delete policy');
select * from finish();
rollback;
