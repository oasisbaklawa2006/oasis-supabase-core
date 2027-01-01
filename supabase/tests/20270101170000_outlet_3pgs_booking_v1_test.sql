-- Contract for 20270101170000_outlet_3pgs_booking_v1.
BEGIN;
SELECT plan(36);

INSERT INTO auth.users (id, email) VALUES
  ('0c7e0000-0000-4000-8000-000000000001', 'outlet-a@outlet.test'),
  ('0c7e0000-0000-4000-8000-000000000002', 'outlet-b@outlet.test'),
  ('0c7e0000-0000-4000-8000-000000000003', 'store@outlet.test'),
  ('0c7e0000-0000-4000-8000-000000000004', 'sales@outlet.test'),
  ('0c7e0000-0000-4000-8000-000000000005', 'admin@outlet.test');
INSERT INTO public.users (id, email, role, is_active)
SELECT a.id, a.email, v.role, true
FROM (VALUES
  ('outlet-a@outlet.test', 'outlet_manager'), ('outlet-b@outlet.test', 'outlet_manager'),
  ('store@outlet.test', 'store_3rd_party'), ('sales@outlet.test', 'sales_executive'),
  ('admin@outlet.test', 'super_admin')) v(email, role)
JOIN auth.users a ON a.email = v.email
ON CONFLICT (id) DO UPDATE SET role = excluded.role, is_active = true;

INSERT INTO public.products (id, name, sku, category, hsn_code) VALUES
  ('0c7e0000-0000-4000-8000-0000000000a1', 'Outlet test item', 'OUT-TEST-1', 'Test', '2106');
INSERT INTO public.inventory_stock_balances (product_id, sku, location_code, available_qty)
VALUES ('0c7e0000-0000-4000-8000-0000000000a1', 'OUT-TEST-1', '3PGS', 10);

SELECT is(public.is_staff_role('outlet_manager'), false, 'an outlet manager is not internal staff');

-- Admin links the logins.
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000001","role":"authenticated"}';
SELECT throws_ok($$SELECT public.assign_outlet_login_v1('0c7e0000-0000-4000-8000-000000000001', 'saket')$$,
  '42501', NULL, 'an outlet cannot link itself');
SELECT throws_ok($$SELECT * FROM public.outlet_3pgs_items_v1()$$, '42501', NULL,
  'an unlinked outlet login sees no stock');

SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000005","role":"authenticated"}';
SELECT lives_ok($$SELECT public.assign_outlet_login_v1('0c7e0000-0000-4000-8000-000000000001', 'saket')$$,
  'an admin links an outlet');
SELECT lives_ok($$SELECT public.assign_outlet_login_v1('0c7e0000-0000-4000-8000-000000000002', 'nsp')$$,
  'an admin links a second outlet');
SELECT throws_ok($$SELECT public.assign_outlet_login_v1('0c7e0000-0000-4000-8000-000000000004', 'nsp')$$,
  '22023', NULL, 'only outlet manager logins can be linked');

-- Outlet A books.
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000001","role":"authenticated"}';
SELECT is(public.outlet_3pgs_context_v1()->>'outlet_code', 'saket', 'the outlet comes from the login');
SELECT is((SELECT available_qty FROM public.outlet_3pgs_items_v1() WHERE sku = 'OUT-TEST-1'), 10::numeric,
  'the outlet sees free stock');
SELECT is((public.book_outlet_3pgs_v1('0c7e0000-0000-4000-8000-0000000000a1', 'OUT-TEST-1', 6, 'a-1')).reserved_qty,
  6::numeric, 'free stock is held at once');
SELECT is((public.book_outlet_3pgs_v1('0c7e0000-0000-4000-8000-0000000000a1', 'OUT-TEST-1', 6, 'a-1')).reserved_qty,
  6::numeric, 'a repeated request returns the same booking');
SELECT is((public.book_outlet_3pgs_v1('0c7e0000-0000-4000-8000-0000000000a1', 'OUT-TEST-1', 7, 'a-2')).reservation_status,
  'partially_reserved', 'the shortfall waits');
SELECT throws_ok($$SELECT public.book_outlet_3pgs_v1('0c7e0000-0000-4000-8000-0000000000a1', 'OUT-TEST-1', 0, 'a-3')$$,
  '22023', NULL, 'zero is refused');
SELECT is_empty($$SELECT 1 FROM public.inventory_reservations$$, 'an outlet cannot read the reservation table');
SELECT is_empty($$SELECT 1 FROM public.inventory_stock_balances$$, 'an outlet cannot read the stock table');
SELECT throws_ok($$SELECT * FROM public.inventory_outlet_members$$, '42501', NULL,
  'an outlet cannot read the login links');

-- Outlet B books with nothing free, and cannot touch A's booking.
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000002","role":"authenticated"}';
SELECT is((public.book_outlet_3pgs_v1('0c7e0000-0000-4000-8000-0000000000a1', 'OUT-TEST-1', 2, 'b-1')).reservation_status,
  'pending', 'with nothing free the whole booking waits');
SELECT is((SELECT count(*) FROM public.list_outlet_3pgs_bookings_v1()), 1::bigint, 'an outlet lists only its own');
RESET ROLE;
CREATE TEMP TABLE ids ON COMMIT DROP AS
  SELECT correlation_id, id FROM public.inventory_reservations WHERE correlation_id IN ('a-1', 'a-2', 'b-1');
GRANT SELECT ON ids TO authenticated;
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000002","role":"authenticated"}';
SELECT throws_ok($$SELECT public.cancel_outlet_3pgs_booking_v1((SELECT id FROM ids WHERE correlation_id='a-1'), 'x-1')$$,
  'P0002', NULL, 'an outlet cannot cancel another outlet''s booking');
SELECT lives_ok($$SELECT public.cancel_outlet_3pgs_booking_v1((SELECT id FROM ids WHERE correlation_id='b-1'), 'b-cancel')$$,
  'a booking with nothing held can be cancelled');

-- Staff without 3PGS authority get nothing.
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000004","role":"authenticated"}';
SELECT throws_ok($$SELECT * FROM public.list_outlet_3pgs_bookings_v1()$$, '42501', NULL, 'sales cannot list bookings');
SELECT throws_ok($$SELECT public.book_outlet_3pgs_v1('0c7e0000-0000-4000-8000-0000000000a1', 'OUT-TEST-1', 1, 's-1')$$,
  '42501', NULL, 'staff cannot book as an outlet');

-- The 3PGS store: cancel one booking, hold the freed stock for the waiting one, send it.
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000003","role":"authenticated"}';
SELECT is((SELECT count(*) FROM public.list_outlet_3pgs_bookings_v1()), 3::bigint, 'the store sees every outlet');
SELECT is((public.cancel_outlet_3pgs_booking_v1((SELECT id FROM ids WHERE correlation_id='a-1'), 'st-1')).reservation_status,
  'cancelled', 'the store cancels a booking');
SELECT is((public.hold_outlet_3pgs_booking_v1((SELECT id FROM ids WHERE correlation_id='a-2'), 'st-2')).reserved_qty,
  7::numeric, 'the store holds stock for the waiting part');
SELECT is((public.hold_outlet_3pgs_booking_v1((SELECT id FROM ids WHERE correlation_id='a-2'), 'st-2')).reserved_qty,
  7::numeric, 'holding twice changes nothing');
-- Receipted stock is batch tracked: two batches, the older one expires later.
RESET ROLE;
SET LOCAL session_replication_role = replica;
INSERT INTO public.b2b_inventory_bins (id, store_code, zone_code, rack_code, shelf_code, bin_code)
VALUES ('0c7e0000-0000-4000-8000-0000000000b1', '3PGS', 'Z', 'R', 'S', 'OUT-TEST-BIN');
CREATE TEMP TABLE lots ON COMMIT DROP AS
  SELECT v.lot, v.days, v.qty, gen_random_uuid() AS line_id, gen_random_uuid() AS task_id
    FROM (VALUES ('LATE', 90, 7), ('SOON', 30, 3)) v(lot, days, qty);
INSERT INTO public.b2b_inventory_receipt_lines (id, receipt_id, product_id, sku)
SELECT line_id, gen_random_uuid(), '0c7e0000-0000-4000-8000-0000000000a1', 'OUT-TEST-1' FROM lots;
INSERT INTO public.b2b_inventory_putaway_tasks (id, receipt_line_id, bin_id, disposition, allocated_qty)
SELECT task_id, line_id, '0c7e0000-0000-4000-8000-0000000000b1', 'accepted', qty FROM lots;
INSERT INTO public.inventory_lot_positions
  (product_id, sku, location_code, bin_id, batch_lot, expiry_date, receipt_line_id, putaway_task_id, available_qty)
SELECT '0c7e0000-0000-4000-8000-0000000000a1', 'OUT-TEST-1', '3PGS', '0c7e0000-0000-4000-8000-0000000000b1',
       lot, current_date + days, line_id, task_id, qty
  FROM lots;
SET LOCAL session_replication_role = origin;
SET LOCAL ROLE authenticated;

SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000001","role":"authenticated"}';
SELECT throws_ok($$SELECT public.send_outlet_3pgs_booking_v1((SELECT id FROM ids WHERE correlation_id='a-2'), 5, 'o-1')$$,
  '42501', NULL, 'an outlet cannot send stock to itself');
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000003","role":"authenticated"}';
SELECT is((public.send_outlet_3pgs_booking_v1((SELECT id FROM ids WHERE correlation_id='a-2'), 5, 'st-3')).issued_qty,
  5::numeric, 'the store sends batch-tracked stock');
SELECT is((public.send_outlet_3pgs_booking_v1((SELECT id FROM ids WHERE correlation_id='a-2'), 5, 'st-3')).issued_qty,
  5::numeric, 'sending twice issues once');
RESET ROLE;
SELECT is((SELECT jsonb_object_agg(batch_lot, available_qty) FROM public.inventory_lot_positions
    WHERE sku = 'OUT-TEST-1'), '{"SOON": 0, "LATE": 5}'::jsonb, 'the earliest expiry batch goes first');
SET LOCAL ROLE authenticated;

-- The outlet confirms what arrived.
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000002","role":"authenticated"}';
RESET ROLE;
CREATE TEMP TABLE issue ON COMMIT DROP AS SELECT id FROM public.rgs_issue_events WHERE correlation_id = 'st-3';
GRANT SELECT ON issue TO authenticated;
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000002","role":"authenticated"}';
SELECT throws_ok($$SELECT public.confirm_outlet_3pgs_receipt_v1((SELECT id FROM issue), 5, 'c-1')$$,
  'P0002', NULL, 'another outlet cannot confirm the delivery');
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000001","role":"authenticated"}';
SELECT is(jsonb_array_length((SELECT unconfirmed FROM public.list_outlet_3pgs_bookings_v1()
    WHERE reservation_id = (SELECT id FROM ids WHERE correlation_id='a-2'))), 1, 'the delivery awaits confirmation');
SELECT is((public.confirm_outlet_3pgs_receipt_v1((SELECT id FROM issue), 4, 'c-2')).status, 'variance',
  'a short delivery is recorded as a variance');
SELECT throws_ok($$SELECT public.confirm_outlet_3pgs_receipt_v1((SELECT id FROM issue), 5, 'c-3')$$,
  '55000', NULL, 'a delivery is confirmed once');

-- Books balance: 10 started, 5 sent, 2 still held, 3 free.
RESET ROLE;
SELECT is((SELECT ARRAY[available_qty, reserved_qty] FROM public.inventory_stock_balances
    WHERE sku = 'OUT-TEST-1' AND location_code = '3PGS'), ARRAY[3, 2]::numeric[], 'stock adds up');
SELECT ok(NOT has_function_privilege('anon', 'public.book_outlet_3pgs_v1(uuid,text,numeric,text)', 'execute'),
  'anonymous users cannot book');
SELECT ok(NOT has_function_privilege('authenticated', 'public.outlet_of_user_v1(uuid)', 'execute'),
  'the outlet lookup is internal');

SELECT * FROM finish();
ROLLBACK;
