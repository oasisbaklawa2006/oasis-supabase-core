-- Contract coverage for 20261226100000_rgs_stock_after_production_v1.sql
begin;
select plan(17);

insert into public.users (id, role) values
  ('17000000-0000-0000-0000-000000000001', 'STORE_READY_GOODS'),
  ('17000000-0000-0000-0000-000000000002', 'SALES_EXECUTIVE');
insert into public.products (id, name, category, sku, hsn_code, production_department) values
  ('27000000-0000-0000-0000-000000000001', 'Cover Test Sweet', 'sweets', 'COVER-TEST-1', '1905', 'arabic_sweets'),
  ('27000000-0000-0000-0000-000000000002', 'Hidden Test Sweet', 'sweets', 'COVER-TEST-2', '1905', 'arabic_sweets');
insert into public.orders (id, order_number, tracking_token, order_origin) values
  ('37000000-0000-0000-0000-000000000001', 'PGTAP-ORD-COVER-1', 'pgtap-fixture-token-cover-1', 'MANUAL');

set local request.jwt.claim.sub = '17000000-0000-0000-0000-000000000001';
set local request.jwt.claim.role = 'authenticated';

select is(
  (select reservation_status from public.reserve_rgs_stock('RGS-COVER-1', '37000000-0000-0000-0000-000000000001',
     '27000000-0000-0000-0000-000000000001', 'COVER-TEST-1', 10, 'B2B', 'corr-cover-reserve')),
  'pending', 'with no stock the reservation waits');

insert into public.inventory_stock_balances (product_id, sku, location_code, available_qty) values
  ('27000000-0000-0000-0000-000000000001', 'COVER-TEST-1', 'FINISHED_GOODS', 4),
  ('27000000-0000-0000-0000-000000000002', 'COVER-TEST-2', 'FINISHED_GOODS', 5);

select is((select available_for_b2b_qty from public.b2b_order_availability where sku = 'COVER-TEST-1'), 4::numeric,
  'finished goods without a profile are visible');
insert into public.b2b_inventory_item_profiles (product_id, sku, item_class, primary_store_code, b2b_relevant)
  values ('27000000-0000-0000-0000-000000000002', 'COVER-TEST-2', 'oasis_manufactured_finished', 'FINISHED_GOODS', false);
select is_empty($$ select 1 from public.b2b_order_availability where sku = 'COVER-TEST-2' $$,
  'a profile that says not relevant still hides the product');

select is(
  (select reserved_qty from public.reserve_rgs_stock('RGS-COVER-1', '37000000-0000-0000-0000-000000000001',
     '27000000-0000-0000-0000-000000000001', 'COVER-TEST-1', 10, 'B2B', 'corr-cover-reserve')),
  0::numeric, 'reserving again returns the same empty reservation');

create temp table r on commit drop as
  select id from public.inventory_reservations where correlation_id = 'corr-cover-reserve';

select throws_ok($$ select public.cover_rgs_reservation_from_stock_v1((select id from r), ' ') $$, '22023', null,
  'a correlation id is required');
select throws_ok($$ select public.cover_rgs_reservation_from_stock_v1(gen_random_uuid(), 'x') $$, 'P0002', null,
  'an unknown reservation is refused');
select is((select reserved_qty from public.cover_rgs_reservation_from_stock_v1((select id from r), 'cover-1')), 4::numeric,
  'what is in stock is reserved');
select is((select reservation_status from public.inventory_reservations where id = (select id from r)), 'partially_reserved',
  'a part cover stays open');
select is((select reserved_qty from public.cover_rgs_reservation_from_stock_v1((select id from r), 'cover-1')), 4::numeric,
  'a repeated call changes nothing');
select results_eq(
  $$ select available_qty, reserved_qty from public.inventory_stock_balances where sku = 'COVER-TEST-1' $$,
  $$ values (0::numeric, 4::numeric) $$, 'stock moves from available to reserved once');

update public.inventory_stock_balances set available_qty = 20 where sku = 'COVER-TEST-1';
select is((select reserved_qty from public.cover_rgs_reservation_from_stock_v1((select id from r), 'cover-2')), 10::numeric,
  'later stock covers the rest and never more than was asked');
select is((select reservation_status from public.inventory_reservations where id = (select id from r)), 'reserved',
  'a full cover is reserved');
select is((select available_qty from public.inventory_stock_balances where sku = 'COVER-TEST-1'), 14::numeric,
  'the surplus stays available');
select lives_ok($$ select public.pick_rgs_reservation((select id from r), 10, 'cover-pick') $$,
  'covered stock can be picked');

set local request.jwt.claim.sub = '17000000-0000-0000-0000-000000000002';
select throws_ok($$ select public.cover_rgs_reservation_from_stock_v1((select id from r), 'cover-3') $$, '42501', null,
  'sales cannot reserve store stock');
select ok(not has_function_privilege('anon', 'public.cover_rgs_reservation_from_stock_v1(uuid,text)', 'EXECUTE'),
  'anonymous callers cannot reach it');
select ok(has_function_privilege('authenticated', 'public.cover_rgs_reservation_from_stock_v1(uuid,text)', 'EXECUTE'),
  'staff can reach it');

select * from finish();
rollback;
