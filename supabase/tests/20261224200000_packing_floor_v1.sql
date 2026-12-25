-- Contract for migration 20261224200000: the Packing and Assembly wall follows orders by itself,
-- keeps every action once, refuses work that does not add up, and moves no stock.
begin;
select plan(68);

insert into auth.users (id, email)
select ('d2000000-0000-4000-8000-00000000000' || n)::uuid, 'floor-' || n || '@example.invalid' from generate_series(1, 9) n;
insert into public.users (id, email, full_name, role, is_active)
select ('d2000000-0000-4000-8000-00000000000' || n)::uuid, 'floor-' || n || '@example.invalid', 'Floor ' || n, r, a
from (values (1, 'HOD_ASSEMBLY', true), (2, 'packing_supervisor', true), (3, 'STORE_READY_GOODS', true),
  (4, 'STORE_3RD_PARTY', true), (5, 'b2b_buyer', true), (6, 'HOD_ASSEMBLY', false), (7, 'tv_assembly', true),
  (8, 'tv_assembly', true), (9, 'tv_3pgs', true)) v(n, r, a);
insert into public.tv_devices (auth_user_id, device_label, tv_group) values
  ('d2000000-0000-4000-8000-000000000007', 'Packing wall', 'PACKING_ASSEMBLY'),
  ('d2000000-0000-4000-8000-000000000008', 'Bakery wall', 'BAKERY');
insert into public.products (id, name, sku, category, hsn_code, base_price) values
  ('d2000000-0000-4000-8000-0000000000a1', 'Hamper one', 'FLOOR-1', 'Ready packs', '19059090', 100),
  ('d2000000-0000-4000-8000-0000000000a2', 'Hamper two', 'FLOOR-2', 'Ready packs', '19059090', 100);
insert into public.product_bom (product_id, component_name, quantity_per_unit, source_department) values
  ('d2000000-0000-4000-8000-0000000000a1', 'Acrylic box', 2, 'third_party_goods_store');
insert into public.orders (id, order_number, tracking_token, order_origin, requested_dispatch_date) values
  ('d2000000-0000-4000-8000-0000000000b1', 'PGTAP-FLOOR-1', 'pgtap-floor-1', 'MANUAL', '2026-12-31'),
  ('d2000000-0000-4000-8000-0000000000b2', 'PGTAP-FLOOR-2', 'pgtap-floor-2', 'MANUAL', null);
insert into public.order_items (id, order_id, product_id, quantity, task_type, notes) values
  ('d2000000-0000-4000-8000-0000000000c1', 'd2000000-0000-4000-8000-0000000000b1', 'd2000000-0000-4000-8000-0000000000a1', 10, 'customer', null),
  ('d2000000-0000-4000-8000-0000000000c2', 'd2000000-0000-4000-8000-0000000000b1', 'd2000000-0000-4000-8000-0000000000a2', 5, null, null),
  ('d2000000-0000-4000-8000-0000000000c3', 'd2000000-0000-4000-8000-0000000000b1', 'd2000000-0000-4000-8000-0000000000a2', 20, 'assembly_support', 'BOM_COMPONENT:box'),
  ('d2000000-0000-4000-8000-0000000000c4', 'd2000000-0000-4000-8000-0000000000b2', 'd2000000-0000-4000-8000-0000000000a1', 4, 'customer', null);
create temp table stock_before as select (select count(*) from public.inventory_movements) n;

create function pg_temp.act_as(n int) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', 'd2000000-0000-4000-8000-00000000000' || n, 'role', 'authenticated')::text, true);
  select set_config('request.jwt.claim.sub', 'd2000000-0000-4000-8000-00000000000' || n, true);
  select set_config('request.jwt.claim.role', 'authenticated', true);
$$;
create function pg_temp.cmd(act text, k int, item int default null, a jsonb default '{}', ord int default null) returns jsonb language sql as $$
  select public.packing_floor_command_v1(act, ('d2000000-0000-4000-8000-000000001' || lpad(k::text, 3, '0'))::uuid,
    ('d2000000-0000-4000-8000-0000000000b' || ord)::uuid, ('d2000000-0000-4000-8000-0000000000c' || item)::uuid, a) $$;
create function pg_temp.slip(n int) returns jsonb language sql as $$
  select o from jsonb_array_elements(public.packing_floor_board_v1()->'orders') o where o->>'order_number' = 'PGTAP-FLOOR-' || n $$;
create function pg_temp.line(item int) returns jsonb language sql as $$
  select i from jsonb_array_elements(public.packing_floor_board_v1()->'orders') o, jsonb_array_elements(o->'items') i
  where i->>'id' = 'd2000000-0000-4000-8000-0000000000c' || item $$;
create function pg_temp.store_status(item int, s text) returns text language sql as $$
  select r->>'status' from jsonb_array_elements(pg_temp.line(item)->'requests') r where r->>'store' = s $$;
grant execute on all functions in schema pg_temp to authenticated;

-- access
select ok(not has_function_privilege('anon', 'public.packing_floor_board_v1()', 'EXECUTE'), 'anon cannot read the wall');
select ok(not has_function_privilege('anon', 'public.packing_floor_command_v1(text,uuid,uuid,uuid,jsonb)', 'EXECUTE'), 'anon cannot change the wall');
select ok(not has_function_privilege('authenticated', 'public.packing_floor_can(text)', 'EXECUTE'), 'the role check is internal');
select is((select count(*)::int from pg_class c where c.relnamespace = 'public'::regnamespace and c.relname like 'packing\_floor\_%'
  and c.relkind = 'r' and (not c.relrowsecurity or has_table_privilege('authenticated', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
  or has_table_privilege('anon', c.oid, 'SELECT,INSERT,UPDATE,DELETE'))), 0, 'no wall table is open to clients');

-- orders arrive by themselves
select is((select count(*)::int from public.packing_floor_orders), 0, 'an order not yet in production is not on the wall');
update public.orders set status = 'manufacturing' where id = 'd2000000-0000-4000-8000-0000000000b1';
select is((select count(*)::int from public.packing_floor_orders), 1, 'an order reaches the wall when it enters production');
update public.orders set status = 'in_production' where id = 'd2000000-0000-4000-8000-0000000000b1';
select is((select count(*)::int from public.packing_floor_orders), 1, 'later production steps do not add it again');

set local role authenticated;
select pg_temp.act_as(5);
select throws_ok($$ select public.packing_floor_board_v1() $$, '42501', 'PACKING_FLOOR_ROLE_REQUIRED', 'a buyer cannot read the wall');
select throws_ok($$ select pg_temp.cmd('accept', 1, null, '{}', 1) $$, '42501', 'PACKING_FLOOR_ROLE_REQUIRED', 'a buyer cannot change the wall');
select pg_temp.act_as(6);
select throws_ok($$ select public.packing_floor_board_v1() $$, '42501', 'PACKING_FLOOR_ROLE_REQUIRED', 'an inactive head cannot read the wall');
select pg_temp.act_as(8);
select throws_ok($$ select public.packing_floor_board_v1() $$, '42501', 'PACKING_FLOOR_ROLE_REQUIRED', 'another department''s TV cannot read the wall');
select pg_temp.act_as(7);
select isnt(pg_temp.slip(1), null, 'the packing TV reads the wall');
select throws_ok($$ select pg_temp.cmd('accept', 1, null, '{}', 1) $$, '42501', 'PACKING_FLOOR_ROLE_REQUIRED', 'the TV cannot change the wall');
select pg_temp.act_as(9);
select isnt(pg_temp.slip(1), null, 'the 3PGS TV reads what Packing waits for');
select throws_ok($$ select pg_temp.cmd('accept', 1, null, '{}', 1) $$, '42501', 'PACKING_FLOOR_ROLE_REQUIRED', 'the 3PGS TV cannot change the wall');
reset role;
update public.tv_devices set tv_group = 'RGS' where auth_user_id = 'd2000000-0000-4000-8000-000000000008';
set local role authenticated;
select pg_temp.act_as(8);
select isnt(pg_temp.slip(1), null, 'the Ready Goods TV reads what Packing waits for');

-- the slip
select pg_temp.act_as(1);
select is(jsonb_array_length(pg_temp.slip(1)->'items'), 2, 'component lines are not shown as products to pack');
select is((pg_temp.slip(1)->>'due_at')::timestamptz, '2026-12-31 18:00+05:30'::timestamptz, 'a date without a time is due at 18:00 IST');
select is(pg_temp.slip(1)->>'due_time_set', 'false', 'and says that no time was set');
select is(pg_temp.line(1)->'components'->0, '{"name": "Acrylic box", "store": "3PGS", "quantity": 20}'::jsonb, 'the material list is scaled to the order');
select ok(not (public.packing_floor_board_v1()::text ~* 'price|company|customer_name'), 'no price or customer is sent');
select is(pg_temp.cmd('set_order', 2, null, '{"source":"wedding","at":"2026-12-31T10:00:00+05:30","priority":true}', 1)->>'already_applied', 'false', 'the head sets source, time and priority');
select is((select row(s->>'source', (s->>'due_at')::timestamptz = '2026-12-31 10:00+05:30', s->>'priority', s->>'accepted_at')::text from pg_temp.slip(1) s),
  '(wedding,t,true,)', 'they show on the slip, which still waits to be accepted');
select throws_ok($$ select pg_temp.cmd('set_order', 3, null, '{"source":"retail"}', 1) $$, '22023', 'PACKING_FLOOR_SOURCE_INVALID', 'an unknown source is refused');
select throws_ok($$ select pg_temp.cmd('set_order', 3, null, '{"at":"soon"}', 1) $$, '22023', 'PACKING_FLOOR_TIME_INVALID', 'a time that is not a time is refused');
select throws_ok($$ select pg_temp.cmd('dance', 3, null, '{}', 1) $$, '22023', 'PACKING_FLOOR_ACTION_UNKNOWN', 'an unknown action is refused');

-- material
select pg_temp.act_as(2);
select lives_ok($$ select pg_temp.cmd('send_bom', 10, 1) $$, 'a supervisor sends the BOM');
select isnt(pg_temp.slip(1)->>'accepted_at', null, 'starting work accepts the slip');
select is(row(pg_temp.store_status(1, '3PGS'), pg_temp.store_status(1, 'RGS'))::text, '(requested,)', 'only the store in the BOM is asked');
select throws_ok($$ select pg_temp.cmd('send_bom', 11, 1) $$, '55000', 'PACKING_FLOOR_BOM_ALREADY_SENT', 'the BOM is not sent twice');
select lives_ok($$ select pg_temp.cmd('send_bom', 12, 2) $$, 'a product without a BOM can be asked for too');
select is(row(pg_temp.store_status(2, '3PGS'), pg_temp.store_status(2, 'RGS'))::text, '(requested,requested)', 'and asks both stores');
select throws_ok($$ select pg_temp.cmd('send_bom', 13, 3) $$, 'P0002', 'PACKING_FLOOR_ITEM_NOT_FOUND', 'a component line has no slip row');
select throws_ok($$ select pg_temp.cmd('store_reply', 14, 1, '{"store":"3PGS","status":"ready"}') $$, '42501', 'PACKING_FLOOR_ROLE_REQUIRED', 'the floor cannot answer for a store');
select pg_temp.act_as(3);
select throws_ok($$ select pg_temp.cmd('store_reply', 14, 1, '{"store":"3PGS","status":"ready"}') $$, '42501', 'PACKING_FLOOR_ROLE_REQUIRED', 'RGS cannot answer for 3PGS');
select throws_ok($$ select pg_temp.cmd('made', 14, 1, '{"quantity":1}') $$, '42501', 'PACKING_FLOOR_ROLE_REQUIRED', 'a store cannot record packing work');
select pg_temp.act_as(4);
select throws_ok($$ select pg_temp.cmd('store_reply', 14, 1, '{"store":"3PGS","status":"promised"}') $$, '22023', 'PACKING_FLOOR_TIME_INVALID', 'a promise needs a time');
select lives_ok($$ select pg_temp.cmd('store_reply', 15, 1, '{"store":"3PGS","status":"promised","at":"2099-01-01T10:00:00Z"}') $$, '3PGS promises a time');
select lives_ok($$ select pg_temp.cmd('store_reply', 16, 1, '{"store":"3PGS","status":"unavailable","note":"no box"}') $$, '3PGS says it has none');
select pg_temp.act_as(2);
select throws_ok($$ select pg_temp.cmd('collect', 17, 1, '{"store":"3PGS"}') $$, '55000', 'PACKING_FLOOR_NOT_READY_AT_STORE', 'material that is not ready cannot be collected');
select lives_ok($$ select pg_temp.cmd('send_bom', 18, 1) $$, 'missing material can be asked for again');
select pg_temp.act_as(4);
select lives_ok($$ select pg_temp.cmd('store_reply', 19, 1, '{"store":"3PGS","status":"ready"}') $$, '3PGS has it ready');
select pg_temp.act_as(2);
select lives_ok($$ select pg_temp.cmd('collect', 20, 1, '{"store":"3PGS"}') $$, 'the floor collects it');
select is(pg_temp.store_status(1, '3PGS'), 'collected', 'and the slip shows it');

-- work, extra stock and handover
select lives_ok($$ select pg_temp.cmd('assign_table', 30, 1, '{"table":"T1"}') $$, 'a product goes to a table');
select is(pg_temp.cmd('made', 31, 1, '{"quantity":6}')->>'extra_quantity', '0', 'part of the order is made');
select is(pg_temp.cmd('made', 31, 1, '{"quantity":6}')->>'already_applied', 'true', 'a retry is not counted again');
select throws_ok($$ select pg_temp.cmd('made', 31, 1, '{"quantity":7}') $$, '23505', 'PACKING_FLOOR_IDEMPOTENCY_CONFLICT', 'a key cannot be reused for other work');
select throws_ok($$ select pg_temp.cmd('send', 32, 1, '{"quantity":7}') $$, '22023', 'PACKING_FLOOR_QUANTITY_TOO_HIGH', 'more than was made cannot be sent');
select throws_ok($$ select pg_temp.cmd('made', 32, 1, '{"quantity":0}') $$, '22023', 'PACKING_FLOOR_QUANTITY_INVALID', 'zero made is refused');
select throws_ok($$ select pg_temp.cmd('made', 32, 1, '{"quantity":"NaN"}') $$, '22023', 'PACKING_FLOOR_QUANTITY_INVALID', 'NaN is refused');
select is(pg_temp.cmd('made', 33, 1, '{"quantity":7,"location":"Shelf 2"}')->>'extra_quantity', '3', 'the surplus becomes extra stock');
select is((select row(e->>'quantity_left', e->>'location')::text from jsonb_array_elements(public.packing_floor_board_v1()->'extra') e), '(3,"Shelf 2")', 'which stays in sight');
select is(pg_temp.line(1)->>'made_qty', '10', 'and the slip stops at the order quantity');
select lives_ok($$ select pg_temp.cmd('correct_made', 34, 1, '{"quantity":9}') $$, 'a miscount can be corrected');
select is((select d->>'made' from jsonb_array_elements(public.packing_floor_board_v1()->'today') d where d->>'name' = 'Hamper one'), '12', 'the day copy counts what was really made');
reset role;
select is((select count(*)::int from public.packing_floor_extra_stock), 1, 'one extra lot exists');
create temp table lot as select id from public.packing_floor_extra_stock;
grant select on lot to authenticated;
set local role authenticated;
select throws_ok($$ select pg_temp.cmd('use_extra', 35, 2, jsonb_build_object('quantity', 1, 'extra_id', (select id from lot))) $$, 'P0002', 'PACKING_FLOOR_EXTRA_NOT_FOUND', 'extra stock of another product cannot be used');
select lives_ok($$ select pg_temp.cmd('use_extra', 36, 1, jsonb_build_object('quantity', 1, 'extra_id', (select id from lot))) $$, 'extra stock fills the balance');
select is(pg_temp.cmd('send', 37, 1, '{"quantity":10}')->>'order_completed', 'false', 'one finished product does not finish the order');
select is((select t->>'order_item_id' from jsonb_array_elements(public.packing_floor_board_v1()->'tables') t where t->>'code' = 'T1'), null, 'its table is free again');
select pg_temp.cmd('made', 38, 2, '{"quantity":5}');
select is(pg_temp.cmd('send', 39, 2, '{"quantity":5}')->>'order_completed', 'true', 'the last product finishes the slip');
select throws_ok($$ select pg_temp.cmd('made', 40, 2, '{"quantity":1}') $$, '55000', 'PACKING_FLOOR_ORDER_CLOSED', 'a finished slip takes no more work');

-- adding by hand, cancelling, taking charge
select throws_ok($$ select pg_temp.cmd('add_order', 50, null, '{"order_number":"PGTAP-FLOOR-2"}') $$, 'P0002', 'PACKING_FLOOR_ORDER_NOT_IN_PRODUCTION', 'an order not released to production cannot be added');
select pg_temp.cmd('take_charge', 51);
select is(public.packing_floor_board_v1()->'in_charge'->>'name', 'Floor 2', 'a deputy can take charge');
reset role;
update public.orders set status = 'manufacturing' where id = 'd2000000-0000-4000-8000-0000000000b2';
update public.orders set status = 'cancelled' where id = 'd2000000-0000-4000-8000-0000000000b2';
select is((select closed_reason from public.packing_floor_orders where order_id = 'd2000000-0000-4000-8000-0000000000b2'), 'cancelled', 'a cancelled order is marked on the wall');

select is((select status from public.orders where id = 'd2000000-0000-4000-8000-0000000000b1'), 'in_production', 'the wall never changes an order status');
select is((select count(*) from public.inventory_movements), (select n from stock_before), 'the wall moves no stock');

select * from finish();
rollback;
