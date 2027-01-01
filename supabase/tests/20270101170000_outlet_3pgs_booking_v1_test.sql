-- Contract for 20270101170000_outlet_3pgs_booking_v1.
BEGIN;
SELECT plan(63);

INSERT INTO auth.users (id, email) VALUES
  ('0c7e0000-0000-4000-8000-000000000001', 'outlet-a@outlet.test'),
  ('0c7e0000-0000-4000-8000-000000000002', 'outlet-b@outlet.test'),
  ('0c7e0000-0000-4000-8000-000000000003', 'store@outlet.test'),
  ('0c7e0000-0000-4000-8000-000000000004', 'sales@outlet.test'),
  ('0c7e0000-0000-4000-8000-000000000005', 'admin@outlet.test'),
  ('0c7e0000-0000-4000-8000-000000000006', 'dispatch@outlet.test'),
  ('0c7e0000-0000-4000-8000-000000000007', 'sales2@outlet.test'),
  ('0c7e0000-0000-4000-8000-000000000008', 'salesmanager@outlet.test');
INSERT INTO public.users (id, email, role, is_active)
SELECT a.id, a.email, v.role, true
FROM (VALUES
  ('outlet-a@outlet.test', 'outlet_manager'), ('outlet-b@outlet.test', 'outlet_manager'),
  ('store@outlet.test', 'store_3rd_party'), ('sales@outlet.test', 'sales_executive'),
  ('admin@outlet.test', 'super_admin'), ('dispatch@outlet.test', 'dispatch_incharge'),
  ('sales2@outlet.test', 'SALES_EXEC'), ('salesmanager@outlet.test', 'sales_manager')) v(email, role)
JOIN auth.users a ON a.email = v.email
ON CONFLICT (id) DO UPDATE SET role = excluded.role, is_active = true;

INSERT INTO public.products (id, name, sku, category, hsn_code) VALUES
  ('0c7e0000-0000-4000-8000-0000000000a1', 'Outlet test item', 'OUT-TEST-1', 'Test', '2106');
INSERT INTO public.inventory_stock_balances (product_id, sku, location_code, available_qty)
VALUES ('0c7e0000-0000-4000-8000-0000000000a1', 'OUT-TEST-1', '3PGS', 10);
INSERT INTO public.inventory_booking_catalogue (product_id, sku, item_kind, supply_type, lead_time_days)
VALUES ('0c7e0000-0000-4000-8000-0000000000a1', 'OUT-TEST-1', 'gift', 'replenishable', 5);

SELECT is(public.is_staff_role('outlet_manager'), false, 'an outlet manager is not internal staff');

-- Admin links the logins.
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000001","role":"authenticated"}';
SELECT throws_ok($$SELECT public.assign_outlet_login_v1('0c7e0000-0000-4000-8000-000000000001', 'saket')$$,
  '42501', NULL, 'an outlet cannot link itself');
SELECT throws_ok($$SELECT * FROM public.booking_3pgs_items_v1()$$, '42501', NULL,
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
SELECT is(public.booking_3pgs_context_v1()->>'outlet_code', 'saket', 'the outlet comes from the login');
SELECT is((SELECT available_qty FROM public.booking_3pgs_items_v1() WHERE sku = 'OUT-TEST-1'), 10::numeric,
  'the outlet sees free stock');
SELECT is((public.book_3pgs_stock_v1('0c7e0000-0000-4000-8000-0000000000a1', 'OUT-TEST-1', 6, 'a-1', 'SO-a-1', current_date + 3)).reserved_qty,
  6::numeric, 'free stock is held at once');
SELECT is((public.book_3pgs_stock_v1('0c7e0000-0000-4000-8000-0000000000a1', 'OUT-TEST-1', 6, 'a-1', 'SO-a-1', current_date + 3)).reserved_qty,
  6::numeric, 'a repeated request returns the same booking');
SELECT is((public.book_3pgs_stock_v1('0c7e0000-0000-4000-8000-0000000000a1', 'OUT-TEST-1', 7, 'a-2', 'SO-a-2', current_date + 3)).reservation_status,
  'partially_reserved', 'the shortfall waits');
SELECT throws_ok($$SELECT public.book_3pgs_stock_v1('0c7e0000-0000-4000-8000-0000000000a1', 'OUT-TEST-1', 1, 'n-1', '  ', current_date)$$,
  '22023', 'Enter the order number this booking is for', 'an order number is compulsory');
SELECT throws_ok($$SELECT public.book_3pgs_stock_v1('0c7e0000-0000-4000-8000-0000000000a1', 'OUT-TEST-1', 1, 'n-2', 'SO-1', NULL)$$,
  '22023', 'Enter the date of dispatch', 'a dispatch date is compulsory');
SELECT throws_ok($$SELECT public.book_3pgs_stock_v1('0c7e0000-0000-4000-8000-0000000000a1', 'OUT-TEST-1', 1, 'n-3', 'SO-1', current_date - 2)$$,
  '22023', 'The date of dispatch cannot be in the past', 'a past date is refused');
SELECT throws_ok($$SELECT public.book_3pgs_stock_v1('0c7e0000-0000-4000-8000-0000000000a1', 'OUT-TEST-1', 6, 'a-1', 'SO-OTHER', current_date + 3)$$,
  '23505', NULL, 'a reused request key cannot move to another order');
SELECT throws_ok($$SELECT public.book_3pgs_stock_v1('0c7e0000-0000-4000-8000-0000000000a1', 'OUT-TEST-1', 0, 'a-3', 'SO-a-3', current_date + 3)$$,
  '22023', NULL, 'zero is refused');
SELECT is_empty($$SELECT 1 FROM public.inventory_reservations$$, 'an outlet cannot read the reservation table');
SELECT is_empty($$SELECT 1 FROM public.inventory_stock_balances$$, 'an outlet cannot read the stock table');
SELECT throws_ok($$SELECT * FROM public.inventory_outlet_members$$, '42501', NULL,
  'an outlet cannot read the login links');

-- Outlet B books with nothing free, and cannot touch A's booking.
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000002","role":"authenticated"}';
SELECT is((public.book_3pgs_stock_v1('0c7e0000-0000-4000-8000-0000000000a1', 'OUT-TEST-1', 2, 'b-1', 'SO-b-1', current_date + 3)).reservation_status,
  'pending', 'with nothing free the whole booking waits');
SELECT is((SELECT count(*) FROM public.list_3pgs_bookings_v1()), 1::bigint, 'an outlet lists only its own');
RESET ROLE;
CREATE TEMP TABLE ids ON COMMIT DROP AS
  SELECT correlation_id, id FROM public.inventory_reservations WHERE correlation_id IN ('a-1', 'a-2', 'b-1');
GRANT SELECT ON ids TO authenticated;
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000002","role":"authenticated"}';
SELECT throws_ok($$SELECT public.cancel_3pgs_booking_v1((SELECT id FROM ids WHERE correlation_id='a-1'), 'x-1')$$,
  'P0002', NULL, 'an outlet cannot cancel another outlet''s booking');
SELECT lives_ok($$SELECT public.cancel_3pgs_booking_v1((SELECT id FROM ids WHERE correlation_id='b-1'), 'b-cancel')$$,
  'a booking with nothing held can be cancelled');

-- Staff who neither book nor keep the store get nothing.
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000006","role":"authenticated"}';
SELECT throws_ok($$SELECT * FROM public.list_3pgs_bookings_v1()$$, '42501', NULL, 'other staff cannot list bookings');
SELECT throws_ok($$SELECT public.book_3pgs_stock_v1('0c7e0000-0000-4000-8000-0000000000a1', 'OUT-TEST-1', 1, 'd-1', 'SO-d-1', current_date + 3)$$,
  '42501', NULL, 'other staff cannot book');
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000004","role":"authenticated"}';
SELECT is((SELECT count(*) FROM public.list_3pgs_bookings_v1()), 0::bigint, 'sales do not see outlet bookings');
SELECT is((SELECT count(*) FROM public.booking_3pgs_items_v1()), 1::bigint, 'sales see the catalogue');

-- The 3PGS store: cancel one booking, hold the freed stock for the waiting one, send it.
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000003","role":"authenticated"}';
SELECT is((SELECT count(*) FROM public.list_3pgs_bookings_v1()), 3::bigint, 'the store sees every outlet');
SELECT is((public.cancel_3pgs_booking_v1((SELECT id FROM ids WHERE correlation_id='a-1'), 'st-1')).reservation_status,
  'cancelled', 'the store cancels a booking');
SELECT is((public.hold_3pgs_booking_v1((SELECT id FROM ids WHERE correlation_id='a-2'), 'st-2')).reserved_qty,
  7::numeric, 'the store holds stock for the waiting part');
SELECT is((public.hold_3pgs_booking_v1((SELECT id FROM ids WHERE correlation_id='a-2'), 'st-2')).reserved_qty,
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
SELECT throws_ok($$SELECT public.send_3pgs_booking_v1((SELECT id FROM ids WHERE correlation_id='a-2'), 5, 'o-1')$$,
  '42501', NULL, 'an outlet cannot send stock to itself');
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000003","role":"authenticated"}';
SELECT is((public.send_3pgs_booking_v1((SELECT id FROM ids WHERE correlation_id='a-2'), 5, 'st-3')).issued_qty,
  5::numeric, 'the store sends batch-tracked stock');
SELECT is((public.send_3pgs_booking_v1((SELECT id FROM ids WHERE correlation_id='a-2'), 5, 'st-3')).issued_qty,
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
SELECT throws_ok($$SELECT public.confirm_3pgs_receipt_v1((SELECT id FROM issue), 5, 'c-1')$$,
  'P0002', NULL, 'another outlet cannot confirm the delivery');
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000001","role":"authenticated"}';
SELECT is(jsonb_array_length((SELECT unconfirmed FROM public.list_3pgs_bookings_v1()
    WHERE reservation_id = (SELECT id FROM ids WHERE correlation_id='a-2'))), 1, 'the delivery awaits confirmation');
SELECT is((public.confirm_3pgs_receipt_v1((SELECT id FROM issue), 4, 'c-2')).status, 'variance',
  'a short delivery is recorded as a variance');
SELECT throws_ok($$SELECT public.confirm_3pgs_receipt_v1((SELECT id FROM issue), 5, 'c-3')$$,
  '55000', NULL, 'a delivery is confirmed once');

-- Books balance: 10 started, 5 sent, 2 still held, 3 free.
RESET ROLE;
SELECT is((SELECT ARRAY[available_qty, reserved_qty] FROM public.inventory_stock_balances
    WHERE sku = 'OUT-TEST-1' AND location_code = '3PGS'), ARRAY[3, 2]::numeric[], 'stock adds up');
SELECT ok(NOT has_function_privilege('anon', 'public.book_3pgs_stock_v1(uuid,text,numeric,text,text,date,text)', 'execute'),
  'anonymous users cannot book');
SELECT ok(NOT has_function_privilege('authenticated', 'public.outlet_of_user_v1(uuid)', 'execute'),
  'the outlet lookup is internal');


-- The store keeps the catalogue; sales ask for replenishable items before any stock exists.
INSERT INTO public.products (id, name, sku, category, hsn_code) VALUES
  ('0c7e0000-0000-4000-8000-0000000000a2', 'Packing test box', 'OUT-TEST-BOX', 'Test', '4819'),
  ('0c7e0000-0000-4000-8000-0000000000a3', 'Imported test tray', 'OUT-TEST-TRAY', 'Test', '4819'),
  ('0c7e0000-0000-4000-8000-0000000000a4', 'Minor test item', 'OUT-TEST-MINOR', 'Test', '4819');
INSERT INTO public.inventory_stock_balances (product_id, sku, location_code, available_qty) VALUES
  ('0c7e0000-0000-4000-8000-0000000000a3', 'OUT-TEST-TRAY', '3PGS', 8),
  ('0c7e0000-0000-4000-8000-0000000000a4', 'OUT-TEST-MINOR', '3PGS', 100);
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000004","role":"authenticated"}';
SELECT throws_ok($$SELECT public.save_3pgs_catalogue_item_v1('0c7e0000-0000-4000-8000-0000000000a2', 'packing', 'replenishable')$$,
  '42501', NULL, 'sales cannot change the catalogue');
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000003","role":"authenticated"}';
SELECT is((SELECT count(*) FROM public.list_3pgs_catalogue_candidates_v1('OUT-TEST-BOX')), 1::bigint,
  'the store finds the product');
SELECT lives_ok($$SELECT public.save_3pgs_catalogue_item_v1('0c7e0000-0000-4000-8000-0000000000a2', 'packing', 'replenishable')$$,
  'the store lists a replenishable item');
SELECT lives_ok($$SELECT public.save_3pgs_catalogue_item_v1('0c7e0000-0000-4000-8000-0000000000a3', 'packing', 'limited')$$,
  'the store lists a limited edition');
SELECT throws_ok($$SELECT public.save_3pgs_catalogue_item_v1('0c7e0000-0000-4000-8000-0000000000a2', 'packing', 'replenishable', 0)$$,
  '22023', NULL, 'a lead time of nothing is refused');

SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000004","role":"authenticated"}';
SELECT results_eq($$SELECT sku, supply_type, lead_time_days FROM public.booking_3pgs_items_v1()
    WHERE item_kind = 'packing' ORDER BY sku$$,
  $$VALUES ('OUT-TEST-BOX'::text, 'replenishable'::text, 6), ('OUT-TEST-TRAY', 'limited', NULL::integer)$$,
  'packing items carry their class, with six days by default');
SELECT throws_ok($$SELECT public.book_3pgs_stock_v1('0c7e0000-0000-4000-8000-0000000000a4', 'OUT-TEST-MINOR', 1, 's-3', 'SO-s-3', current_date + 3)$$,
  'P0002', NULL, 'stock outside the catalogue cannot be booked');
SELECT throws_ok($$SELECT public.book_3pgs_stock_v1('0c7e0000-0000-4000-8000-0000000000a3', 'OUT-TEST-TRAY', 9, 's-4', 'SO-s-4', current_date + 3)$$,
  '55000', NULL, 'a limited edition cannot be overbooked');
SELECT is((public.book_3pgs_stock_v1('0c7e0000-0000-4000-8000-0000000000a3', 'OUT-TEST-TRAY', 8, 's-5', 'SO-s-5', current_date + 3)).reservation_status,
  'reserved', 'a limited edition is blocked up to what is free');
SELECT is((public.book_3pgs_stock_v1('0c7e0000-0000-4000-8000-0000000000a2', 'OUT-TEST-BOX', 50, 's-2', 'SO-1001', current_date + 7, 'Wedding order')).reservation_status, 'pending', 'sales can ask with nothing in stock');
SELECT results_eq($$SELECT waiting_qty, order_number, dispatch_date, note, requirement_status, is_mine
    FROM public.list_3pgs_bookings_v1() WHERE sku = 'OUT-TEST-BOX'$$,
  $$VALUES (50::numeric, 'SO-1001'::text, current_date + 7, 'Wedding order'::text, 'open'::text, true)$$,
  'the booking carries its date, note and requirement');

SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000007","role":"authenticated"}';
SELECT is((SELECT count(*) FROM public.list_3pgs_bookings_v1()), 0::bigint, 'another sales person does not see it');
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000008","role":"authenticated"}';
SELECT is((SELECT count(*) FROM public.list_3pgs_bookings_v1()), 2::bigint, 'a sales manager sees sales bookings');

RESET ROLE;
SELECT is((SELECT shortage_qty FROM public.b2b_procurement_requirements
    WHERE sku = 'OUT-TEST-BOX' AND status = 'open'), 50::numeric, 'the shortfall became a requirement');
-- Stock arrives; the store holds it and the requirement is withdrawn.
INSERT INTO public.inventory_stock_balances (product_id, sku, location_code, available_qty)
VALUES ('0c7e0000-0000-4000-8000-0000000000a2', 'OUT-TEST-BOX', '3PGS', 30);
CREATE TEMP TABLE sale ON COMMIT DROP AS SELECT id FROM public.inventory_reservations WHERE correlation_id = 's-2';
GRANT SELECT ON sale TO authenticated;
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000003","role":"authenticated"}';
SELECT is((public.hold_3pgs_booking_v1((SELECT id FROM sale), 'st-9')).reserved_qty, 30::numeric,
  'the store holds what arrived for the sales booking');
RESET ROLE;
SELECT is((SELECT shortage_qty FROM public.b2b_procurement_requirements
    WHERE sku = 'OUT-TEST-BOX' AND status = 'open'), 20::numeric, 'the requirement shrinks to the shortfall');
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000003","role":"authenticated"}';
SELECT is((public.send_3pgs_booking_v1((SELECT id FROM sale), 10, 'st-10')).destination_type, 'internal',
  'the store sends to sales');
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000004","role":"authenticated"}';
SELECT is((public.cancel_3pgs_booking_v1((SELECT id FROM sale), 's-cancel')).reserved_qty, 0::numeric,
  'sales cancel the rest of their booking');
RESET ROLE;
SELECT is((SELECT status FROM public.b2b_procurement_requirements WHERE sku = 'OUT-TEST-BOX'), 'cancelled',
  'cancelling withdraws the untouched requirement');


SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000003","role":"authenticated"}';
SELECT lives_ok($$SELECT public.remove_3pgs_catalogue_item_v1('0c7e0000-0000-4000-8000-0000000000a3', 'OUT-TEST-TRAY')$$,
  'the store takes an item off the catalogue');
SET LOCAL request.jwt.claims = '{"sub":"0c7e0000-0000-4000-8000-000000000004","role":"authenticated"}';
SELECT is((SELECT count(*) FROM public.booking_3pgs_items_v1() WHERE sku = 'OUT-TEST-TRAY'), 0::bigint,
  'and it is no longer offered');
RESET ROLE;

SELECT * FROM finish();
ROLLBACK;
