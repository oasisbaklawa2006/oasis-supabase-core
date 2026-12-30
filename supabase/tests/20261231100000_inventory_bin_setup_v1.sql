-- Contract for 20261231100000_inventory_bin_setup_v1.
BEGIN;
SELECT plan(12);

INSERT INTO auth.users (id, email) VALUES
  ('b1000000-0000-4000-8000-000000000001', 'bins-admin@t.test'),
  ('b1000000-0000-4000-8000-000000000002', 'bins-3pgs@t.test'),
  ('b1000000-0000-4000-8000-000000000003', 'bins-buyer@t.test');
SELECT set_config('oasis.staff_authority', 'governed', true);
INSERT INTO public.users (id, email, role, is_active) VALUES
  ('b1000000-0000-4000-8000-000000000001', 'bins-admin@t.test', 'ADMIN', true),
  ('b1000000-0000-4000-8000-000000000002', 'bins-3pgs@t.test', 'STORE_3RD_PARTY', true),
  ('b1000000-0000-4000-8000-000000000003', 'bins-buyer@t.test', 'B2B_BUYER', true)
ON CONFLICT (id) DO UPDATE SET role = excluded.role, is_active = true;

CREATE FUNCTION pg_temp.act_as(p_id text) RETURNS void LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claims', json_build_object('sub', p_id, 'role', 'authenticated')::text, true);
  SELECT set_config('request.jwt.claim.sub', p_id, true);
$$;

SELECT pg_temp.act_as('b1000000-0000-4000-8000-000000000001');
SELECT is((SELECT count(*)::int FROM public.add_b2b_inventory_bins('FINISHED_GOODS', 'a', 'r1', 2, 3)), 6, 'a rack of 2 shelves by 3 bins makes 6');
SELECT ok(EXISTS (SELECT 1 FROM public.b2b_inventory_bins WHERE bin_code = 'FG-A-R1-02-03' AND zone_code = 'A' AND shelf_code = '02'), 'labels carry store, zone, rack, shelf and bin');
SELECT is((SELECT count(*)::int FROM public.add_b2b_inventory_bins('FINISHED_GOODS', 'A', 'R1', 3, 3)), 3, 'adding again creates only the missing shelf');
SELECT throws_ok($$SELECT public.add_b2b_inventory_bins('FINISHED_GOODS', 'A B', 'R1', 1, 1)$$, '22023', NULL, 'a zone with a space is refused');
SELECT throws_ok($$SELECT public.add_b2b_inventory_bins('FINISHED_GOODS', 'A', 'R1', 21, 1)$$, '22023', NULL, 'more than 20 shelves is refused');
SELECT throws_ok($$SELECT public.add_b2b_inventory_bins('NOPE', 'A', 'R1', 1, 1)$$, '22023', NULL, 'an unknown store is refused');
SELECT is((public.set_b2b_inventory_bin_active((SELECT id FROM public.b2b_inventory_bins WHERE bin_code = 'FG-A-R1-01-01'), false)).active, false, 'a bin can be switched off');

SELECT pg_temp.act_as('b1000000-0000-4000-8000-000000000002');
SELECT is((SELECT count(*)::int FROM public.add_b2b_inventory_bins('3PGS', 'A', 'R1', 1, 2)), 2, 'the third-party store keeper can add to their store');
SELECT throws_ok($$SELECT public.add_b2b_inventory_bins('FINISHED_GOODS', 'B', 'R1', 1, 1)$$, '42501', NULL, 'and not to the ready goods store');

SELECT pg_temp.act_as('b1000000-0000-4000-8000-000000000003');
SELECT throws_ok($$SELECT public.add_b2b_inventory_bins('3PGS', 'B', 'R1', 1, 1)$$, '42501', NULL, 'a buyer cannot add bins');

SELECT ok(NOT has_function_privilege('anon', 'public.add_b2b_inventory_bins(text, text, text, integer, integer, text)', 'EXECUTE'), 'anon cannot add bins');
SELECT ok(NOT has_function_privilege('anon', 'public.set_b2b_inventory_bin_active(uuid, boolean)', 'EXECUTE'), 'anon cannot switch bins');

SELECT * FROM finish();
ROLLBACK;
