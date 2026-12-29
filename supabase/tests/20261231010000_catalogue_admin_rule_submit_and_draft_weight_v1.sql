-- Contract for migration 20261231010000_catalogue_admin_rule_submit_and_draft_weight_v1.sql.
BEGIN;
SELECT plan(14);

SET LOCAL session_replication_role = replica;
INSERT INTO auth.users (id, email) VALUES
  ('c7100000-0000-4000-8000-000000000001', 'rule-admin@test.invalid');
INSERT INTO public.users (id, role, name, is_active) VALUES
  ('c7100000-0000-4000-8000-000000000001', 'admin', 'Rule Admin', true);
INSERT INTO public.user_role_map (user_id, role_id)
SELECT 'c7100000-0000-4000-8000-000000000001', id FROM public.roles WHERE role_key = 'admin';
INSERT INTO public.products (id, name, category, sku, hsn_code, gst_rate, production_department, is_active, visible_in_catalog, is_catalogue_ready, usage_scope, net_weight_g, net_weight_grams) VALUES
  ('c7100000-0000-4000-8000-0000000000a1', 'Weight Product', 'sweets', 'RULE-WEIGHT-A', '2106', 5, 'fusion_sweets', true, false, false, 'internal_only', 500, 500);
SET LOCAL session_replication_role = origin;

SET LOCAL request.jwt.claim.sub = 'c7100000-0000-4000-8000-000000000001';
SET LOCAL ROLE authenticated;
SELECT ok(public.has_catalogue_permission('catalogue.pricing.submit'), 'admin may submit pricing');
SELECT ok(public.has_catalogue_permission('catalogue.moq.submit'), 'admin may submit MOQ');
SELECT is(
  (SELECT already_pending FROM public.submit_catalogue_pricing_draft_v1('create', NULL,
    '{"product_id":"c7100000-0000-4000-8000-0000000000a1","price_channel":"b2b","scope":"product_pricing_rule"}')),
  false, 'admin submits a price proposal');
SELECT lives_ok($$INSERT INTO public.catalogue_moq_drafts
  (source_app, target_table, operation, status, submitted_by, payload) VALUES
  ('catalogue_app', 'product_moq_rules', 'create', 'pending_approval', 'c7100000-0000-4000-8000-000000000001',
   '{"product_id":"c7100000-0000-4000-8000-0000000000a1","scope":"product_moq_rule"}')$$,
  'admin submits an MOQ proposal');
SELECT ok(NOT public.is_catalogue_reviewer(), 'admin still cannot review');
SELECT throws_ok($$SELECT public.approve_catalogue_pricing_draft(
    (SELECT id FROM public.catalogue_pricing_drafts WHERE submitted_by = 'c7100000-0000-4000-8000-000000000001' LIMIT 1))$$,
  'P0001', 'Catalogue reviewer permission required', 'admin cannot approve their own price');
RESET ROLE;

-- The helper is internal to approval; call it as the function owner.
SELECT public.catalogue_apply_product_builder_fields_v1('c7100000-0000-4000-8000-0000000000a1',
  '{"packing":{"net_weight_g":"450"}}');
SELECT is(net_weight_grams, 450::numeric, 'approved net weight reaches net_weight_grams')
  FROM public.products WHERE id = 'c7100000-0000-4000-8000-0000000000a1';
SELECT is(net_weight_g, 450::numeric, 'and net_weight_g')
  FROM public.products WHERE id = 'c7100000-0000-4000-8000-0000000000a1';

SELECT public.catalogue_apply_product_builder_fields_v1('c7100000-0000-4000-8000-0000000000a1',
  '{"packing":{"net_weight_g":250,"content_quantity":{"unit":"pcs","value":12}}}');
SELECT is(net_weight_grams, 250::numeric, 'a piece-counted pack keeps its approved weight')
  FROM public.products WHERE id = 'c7100000-0000-4000-8000-0000000000a1';

SELECT public.catalogue_apply_product_builder_fields_v1('c7100000-0000-4000-8000-0000000000a1',
  '{"packing":{"net_weight_g":""}}');
SELECT public.catalogue_apply_product_builder_fields_v1('c7100000-0000-4000-8000-0000000000a1',
  '{"packing":{"net_weight_g":0}}');
SELECT public.catalogue_apply_product_builder_fields_v1('c7100000-0000-4000-8000-0000000000a1',
  '{"packing":{"net_weight_g":"about 1 kg"}}');
SELECT is(net_weight_grams, 250::numeric, 'blank, zero and text change nothing')
  FROM public.products WHERE id = 'c7100000-0000-4000-8000-0000000000a1';

-- Typed weight content is written by approval before the helper and stays the authority.
UPDATE public.products SET net_weight_grams = 1000 WHERE id = 'c7100000-0000-4000-8000-0000000000a1';
SELECT public.catalogue_apply_product_builder_fields_v1('c7100000-0000-4000-8000-0000000000a1',
  '{"packing":{"net_weight_g":900,"content_quantity":{"unit":"kg","value":1}}}');
SELECT is(net_weight_grams, 1000::numeric, 'typed weight content wins')
  FROM public.products WHERE id = 'c7100000-0000-4000-8000-0000000000a1';
SELECT is(net_weight_g, 1000::numeric, 'and the older column follows it')
  FROM public.products WHERE id = 'c7100000-0000-4000-8000-0000000000a1';

SELECT ok(NOT has_function_privilege('authenticated', 'public.catalogue_apply_product_builder_fields_v1(uuid,jsonb)', 'EXECUTE'),
  'the helper stays internal');
SELECT is((SELECT count(*)::int FROM public.role_permission_map m
  JOIN public.roles r ON r.id = m.role_id JOIN public.permissions p ON p.id = m.permission_id
  WHERE r.role_key = 'support_executive' AND p.permission_key IN ('catalogue.pricing.submit','catalogue.moq.submit')),
  0, 'no other role gained the permissions');

SELECT * FROM finish();
ROLLBACK;
