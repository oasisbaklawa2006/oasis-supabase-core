begin;
-- Contract for 20261231030000_tv_department_queue_board_fields_v1.sql
select plan(8);

insert into auth.users (id, email) values
  ('16000000-0000-0000-0000-000000000001', 'admin-board@pgtap.invalid'),
  ('16000000-0000-0000-0000-000000000002', 'employee-board@pgtap.invalid'),
  ('16000000-0000-0000-0000-000000000003', 'tv-bakery-board@pgtap.invalid');
insert into public.users (id, email, role) values
  ('16000000-0000-0000-0000-000000000001', 'admin-board@pgtap.invalid', 'super_admin'),
  ('16000000-0000-0000-0000-000000000002', 'employee-board@pgtap.invalid', 'PROD_ARABIC'),
  ('16000000-0000-0000-0000-000000000003', 'tv-bakery-board@pgtap.invalid', 'tv_ready');

set local request.jwt.claim.sub = '16000000-0000-0000-0000-000000000001';
set local request.jwt.claim.role = 'authenticated';
select public.register_tv_device('16000000-0000-0000-0000-000000000003', 'TV Bakery Board', 'BAKERY');

insert into public.products (id, name, category, sku, hsn_code, production_department, image_url) values
  ('26000000-0000-0000-0000-000000000001', 'Bakery Board Item', 'sweets', 'BK-BOARD-1', '1905', 'bakery', 'https://example.invalid/bk.jpg');
insert into public.companies (id, business_name, status) values
  ('36000000-0000-0000-0000-000000000001', 'Board Test Foods', 'active');
set local session_replication_role = replica;
insert into public.orders (id, order_number, tracking_token, order_origin, company_id, requested_dispatch_date) values
  ('37000000-0000-0000-0000-000000000001', 'PGTAP-ORD-TVBOARD-1', 'pgtap-fixture-token-tvboard-1', 'MANUAL',
   '36000000-0000-0000-0000-000000000001', '2027-01-05');
set local session_replication_role = default;
insert into public.production_jobs (id, order_id, product_id, department, canonical_department, assigned_qty, status) values
  ('46000000-0000-0000-0000-000000000001', '37000000-0000-0000-0000-000000000001', '26000000-0000-0000-0000-000000000001', 'BAKERY', 'BAKERY', 5, 'pending'),
  ('46000000-0000-0000-0000-000000000002', null, null, 'BAKERY', 'BAKERY', 3, 'pending');

select ok(
  (select prosecdef and proconfig @> array['search_path=""'] from pg_proc
    where oid = 'public.tv_department_production_queue_board_v1()'::regprocedure),
  'board queue is SECURITY DEFINER with an empty search_path');
select ok(
  has_function_privilege('authenticated', 'public.tv_department_production_queue_board_v1()', 'execute')
  and not has_function_privilege('anon', 'public.tv_department_production_queue_board_v1()', 'execute'),
  'authenticated can execute; anon cannot');
select is(
  pg_get_function_result('public.tv_department_production_queue_board_v1()'::regprocedure),
  'TABLE(id uuid, order_id uuid, product_id uuid, department text, assigned_qty numeric, produced_qty numeric, batch_number text, priority text, stage text, status text, created_at timestamp with time zone, product_name text, sku text, image_url text, order_number text, customer_name text, due_date date)',
  'no price, payment, contact or address column');

set local request.jwt.claim.sub = '16000000-0000-0000-0000-000000000002';
select is((select count(*) from public.tv_department_production_queue_board_v1()), 0::bigint,
  'an ordinary staff account reads no rows');

set local request.jwt.claim.sub = '16000000-0000-0000-0000-000000000003';
select is(
  (select concat_ws('|', product_name, image_url, order_number, customer_name, due_date)
     from public.tv_department_production_queue_board_v1() where id = '46000000-0000-0000-0000-000000000001'),
  'Bakery Board Item|https://example.invalid/bk.jpg|PGTAP-ORD-TVBOARD-1|Board Test Foods|2027-01-05',
  'the device sees photo, order, customer and dispatch date');
select ok(
  exists (select 1 from public.tv_department_production_queue_board_v1()
           where id = '46000000-0000-0000-0000-000000000002' and order_number is null and customer_name is null and due_date is null),
  'a stock job with no order still appears, with nothing invented');
select is(
  (select array_agg(id order by id) from public.tv_department_production_queue_board_v1()),
  (select array_agg(id order by id) from public.tv_department_production_queue_named_v1()),
  'exactly the same rows as the named queue');

reset role;
set local request.jwt.claim.sub = '';
select is((select count(*) from public.tv_department_production_queue_board_v1()), 0::bigint,
  'no identity, no rows');

select * from finish();
rollback;
