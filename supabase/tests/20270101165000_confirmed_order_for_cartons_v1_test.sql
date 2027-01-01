-- Contract for 20270101165000_confirmed_order_for_cartons_v1.
BEGIN;
SELECT plan(8);

SET LOCAL session_replication_role = replica;
INSERT INTO public.orders (id, order_number, tracking_token, order_origin, status) VALUES
  ('37165000-0000-4000-8000-000000000001', 'PGTAP-SUBMITTED', 'pgtap-165000-a', 'MANUAL', 'submitted'),
  ('37165000-0000-4000-8000-000000000002', 'PGTAP-CONFIRMED', 'pgtap-165000-b', 'MANUAL', 'manufacturing');
SET LOCAL session_replication_role = origin;

SELECT throws_like(
  $$ INSERT INTO public.ols_cartons(carton_no, order_ref, status) VALUES ('PG-165-1', 'PGTAP-SUBMITTED', 'draft') $$,
  'TRACE_ORDER_NOT_CONFIRMED%', 'no carton for an unconfirmed order');
SELECT lives_ok(
  $$ INSERT INTO public.ols_cartons(carton_no, order_ref, status) VALUES ('PG-165-2', 'PGTAP-CONFIRMED', 'draft') $$,
  'a confirmed order gets a carton');
SELECT lives_ok(
  $$ INSERT INTO public.ols_cartons(carton_no, order_ref, status) VALUES ('PG-165-3', 'PGTAP-NO-SUCH-ORDER', 'draft') $$,
  'a reference with no order is left as before');
SELECT throws_like(
  $$ UPDATE public.ols_cartons SET order_ref = 'PGTAP-SUBMITTED', status = 'packed' WHERE carton_no = 'PG-165-2' $$,
  'TRACE_ORDER_NOT_CONFIRMED%', 'a carton cannot be moved onto an unconfirmed order');
SELECT lives_ok(
  $$ UPDATE public.ols_cartons SET status = 'packed' WHERE carton_no = 'PG-165-2' $$,
  'a confirmed order packs');

SET LOCAL session_replication_role = replica;
UPDATE public.orders SET status = 'cancelled' WHERE order_number = 'PGTAP-CONFIRMED';
SET LOCAL session_replication_role = origin;
SELECT throws_like(
  $$ UPDATE public.ols_cartons SET status = 'dispatched' WHERE carton_no = 'PG-165-2' $$,
  'TRACE_ORDER_NOT_CONFIRMED%', 'a cancelled order cannot dispatch');
SELECT lives_ok(
  $$ UPDATE public.ols_cartons SET status = 'draft' WHERE carton_no = 'PG-165-2' $$,
  'a carton can be returned to draft');
SELECT ok(NOT has_function_privilege('authenticated', 'public.trace_require_confirmed_order_v1()', 'execute'),
  'no app user can call the guard');

SELECT * FROM finish();
ROLLBACK;
