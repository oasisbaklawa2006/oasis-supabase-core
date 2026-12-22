-- Contract for migration 20261222120000_revoke_contributor_bom_submit_v1.sql.
BEGIN;
SELECT plan(11);

SET LOCAL session_replication_role = replica;
INSERT INTO auth.users (id, email) VALUES
  ('b5600000-0000-4000-8000-000000000001', 'pb-bomrev-admin@test.invalid'),
  ('b5600000-0000-4000-8000-000000000002', 'pb-bomrev-contributor@test.invalid');
INSERT INTO public.users (id, role, name, is_active) VALUES
  ('b5600000-0000-4000-8000-000000000001', 'super_admin', 'PB BOMRev Admin', true),
  ('b5600000-0000-4000-8000-000000000002', 'catalogue_contributor', 'PB BOMRev Contributor', true);
INSERT INTO public.user_role_map (user_id, role_id)
SELECT 'b5600000-0000-4000-8000-000000000002', id FROM public.roles
WHERE role_key = 'catalogue_contributor';
INSERT INTO public.products (id, name, category, sku, hsn_code, gst_rate, production_department, is_active, visible_in_catalog, is_catalogue_ready, usage_scope) VALUES
  ('b5600000-0000-4000-8000-0000000000a1', 'PB BOMRev Product', 'sweets', 'PB-BOMREV-A', '2106', 5, 'fusion_sweets', true, false, false, 'internal_only'),
  ('b5600000-0000-4000-8000-0000000000a2', 'PB BOMRev Component', 'sweets', 'PB-BOMREV-C', '2106', 5, 'fusion_sweets', true, false, false, 'internal_only');
INSERT INTO public.product_bom (product_id, component_product_id, component_name, quantity_per_unit)
VALUES ('b5600000-0000-4000-8000-0000000000a1', 'b5600000-0000-4000-8000-0000000000a2', 'PB BOMRev Component', 1);
SET LOCAL session_replication_role = origin;

SELECT ok(
  EXISTS (SELECT 1 FROM public.permissions WHERE permission_key = 'catalogue.bom.submit'),
  'catalogue.bom.submit permission exists for other roles'
);

SET LOCAL request.jwt.claim.sub = 'b5600000-0000-4000-8000-000000000002';
SET LOCAL ROLE authenticated;
SELECT ok(NOT public.has_catalogue_permission('catalogue.bom.submit'), 'contributor has no BOM submit grant after revoke');
SELECT ok(public.has_catalogue_permission('catalogue.media.submit'), 'contributor retains media submit grant');
SELECT ok(NOT public.is_catalogue_reviewer(), 'contributor is not a catalogue reviewer');
SELECT ok(
  EXISTS (
    SELECT 1 FROM public.role_permission_map rpm
      JOIN public.roles r ON r.id = rpm.role_id
      JOIN public.permissions p ON p.id = rpm.permission_id
    WHERE r.role_key = 'catalogue_contributor' AND p.permission_key = 'catalogue.media.submit'
  ),
  'contributor role_permission_map includes catalogue.media.submit'
);
SELECT is(
  (SELECT count(*)::int FROM public.role_permission_map rpm
    JOIN public.roles r ON r.id = rpm.role_id
    JOIN public.permissions p ON p.id = rpm.permission_id
    WHERE r.role_key = 'catalogue_contributor' AND p.permission_key = 'catalogue.bom.submit'),
  0,
  'no role_permission_map row links contributor to catalogue.bom.submit'
);
SELECT throws_ok(
  $$INSERT INTO public.catalogue_bom_drafts
    (id, source_app, target_table, operation, status, submitted_by, payload) VALUES
    ('b5600000-0000-4000-8000-0000000000d1', 'catalogue_app', 'product_bom', 'create', 'pending_approval',
     'b5600000-0000-4000-8000-000000000002',
     '{"product_id":"b5600000-0000-4000-8000-0000000000a1","component_product_id":"b5600000-0000-4000-8000-0000000000a2","component_name":"blocked","quantity_per_unit":1}')$$,
  '42501', NULL, 'contributor cannot insert catalogue_bom_drafts'
);
SELECT throws_ok(
  $$INSERT INTO public.product_bom (product_id, component_product_id, component_name, quantity_per_unit)
    VALUES ('b5600000-0000-4000-8000-0000000000a1', 'b5600000-0000-4000-8000-0000000000a2', 'Forbidden', 1)$$,
  '42501', NULL, 'contributor cannot insert product_bom'
);
WITH changed AS (
  UPDATE public.product_bom SET quantity_per_unit = 2
  WHERE product_id = 'b5600000-0000-4000-8000-0000000000a1' RETURNING 1
) SELECT is(count(*)::int, 0, 'contributor cannot update product_bom') FROM changed;
WITH changed AS (
  DELETE FROM public.product_bom
  WHERE product_id = 'b5600000-0000-4000-8000-0000000000a1' RETURNING 1
) SELECT is(count(*)::int, 0, 'contributor cannot delete product_bom') FROM changed;
SELECT lives_ok(
  $$INSERT INTO public.catalogue_media_submissions
    (id, source_app, target_table, operation, status, submitted_by, payload) VALUES
    ('b5600000-0000-4000-8000-0000000000b1', 'catalogue_app', 'product_media', 'create', 'pending_approval',
     'b5600000-0000-4000-8000-000000000002',
     '{"product_id":"b5600000-0000-4000-8000-0000000000a1","type":"lifestyle","file_url":"https://example.invalid/pb-bomrev.jpg","audience":"internal_only","slot_type":"b2b_descriptive"}')$$,
  'contributor may still submit media drafts'
);
RESET ROLE;

SELECT * FROM finish();
ROLLBACK;