-- Contract for migration 20261218043620_product_builder_contributor_reference_access_v1.sql
BEGIN;
SELECT plan(17);

-- Transaction-local fixtures. Disable triggers only for fixture setup.
SELECT set_config('request.jwt.claims', '{"role":"service_role"}', true);
SET LOCAL session_replication_role = replica;
INSERT INTO auth.users(id, email) VALUES
 ('b5500000-0000-4000-8000-000000000001','pb-admin@test.invalid'),
 ('b5500000-0000-4000-8000-000000000002','pb-contributor@test.invalid'),
 ('b5500000-0000-4000-8000-000000000003','pb-unprivileged@test.invalid');
INSERT INTO public.users(id, role, name, is_active) VALUES
 ('b5500000-0000-4000-8000-000000000001','admin','PB Admin',true),
 ('b5500000-0000-4000-8000-000000000002','catalogue_contributor','PB Contributor',true),
 ('b5500000-0000-4000-8000-000000000003','staff','PB Unprivileged',true);
INSERT INTO public.permissions(id,permission_key,module_name,permission_name)
 VALUES ('b5500000-0000-0000-0000-000000000201','catalogue.products.submit','catalogue','Submit product drafts')
 ON CONFLICT (permission_key) DO NOTHING;
INSERT INTO public.roles(id,role_key,role_name,is_active)
 VALUES ('b5500000-0000-0000-0000-000000000202','catalogue_contributor','Catalogue contributor',true)
 ON CONFLICT (role_key) DO NOTHING;
INSERT INTO public.role_permission_map(role_id,permission_id)
 SELECT r.id,p.id FROM public.roles r CROSS JOIN public.permissions p
 WHERE r.role_key='catalogue_contributor' AND p.permission_key='catalogue.products.submit'
 ON CONFLICT (role_id,permission_id) DO NOTHING;
INSERT INTO public.user_role_map(user_id,role_id)
 SELECT 'b5500000-0000-4000-8000-000000000002',id FROM public.roles WHERE role_key='catalogue_contributor'
 ON CONFLICT (user_id,role_id) DO NOTHING;
INSERT INTO public.product_taxonomy_options(id,kind,value,label,status) VALUES
 ('b5500000-0000-4000-8000-0000000000a1','category','PB-RLS-active','PB RLS active','active'),
 ('b5500000-0000-4000-8000-0000000000a2','category','PB-RLS-pending','PB RLS pending','pending_approval');
INSERT INTO public.carton_fitments(id,fitment_code,version,label,length_cm,width_cm,height_cm,empty_carton_weight_kg,pack_code,status) VALUES
 ('b5500000-0000-4000-8000-0000000000b1','PB-RLS-A',1,'Active',30,20,10,0.5,'A1','active'),
 ('b5500000-0000-4000-8000-0000000000b2','PB-RLS-P',1,'Pending',30,20,10,0.5,'A1','pending_approval');
INSERT INTO public.products(id,name,category,sku,hsn_code,gst_rate,production_department,is_active,visible_in_catalog,is_catalogue_ready,usage_scope) VALUES
 ('b5500000-0000-4000-8000-0000000000c1','PB RLS hamper','hampers','PB-RLS-HAMP','9999',18,'fusion_sweets',true,false,false,'internal_only'),
 ('b5500000-0000-4000-8000-0000000000c2','PB RLS internal','sweets','PB-RLS-INT','2106',5,'fusion_sweets',true,false,false,'internal_only');
INSERT INTO public.product_bom(product_id,component_product_id,component_name,quantity_per_unit)
 VALUES ('b5500000-0000-4000-8000-0000000000c1','b5500000-0000-4000-8000-0000000000c2','PB RLS component',1);
SET LOCAL session_replication_role = origin;

SET LOCAL request.jwt.claim.sub = 'b5500000-0000-4000-8000-000000000002';
SET LOCAL ROLE authenticated;
SELECT ok(public.can_read_product_builder_reference_v1(), 'contributor is an authorized reference reader');
SELECT is((SELECT count(*)::int FROM public.product_taxonomy_options WHERE value='PB-RLS-active'),1,'active taxonomy visible');
SELECT is((SELECT count(*)::int FROM public.product_taxonomy_options WHERE value='PB-RLS-pending'),0,'pending taxonomy hidden');
SELECT is((SELECT count(*)::int FROM public.product_taxonomy_active_options_v1('category') WHERE value='PB-RLS-active'),1,'active dropdown RPC visible');
SELECT is((SELECT count(*)::int FROM public.carton_fitments WHERE fitment_code='PB-RLS-A'),1,'active fitment visible');
SELECT is((SELECT count(*)::int FROM public.carton_fitments WHERE fitment_code='PB-RLS-P'),0,'pending fitment hidden');
SELECT is((SELECT count(*)::int FROM public.products WHERE sku='PB-RLS-INT' AND usage_scope='internal_only'),1,'internal SKU visible for selection');
SELECT throws_ok($$INSERT INTO public.product_bom(product_id,component_product_id,component_name,quantity_per_unit)
 VALUES ('b5500000-0000-4000-8000-0000000000c1','b5500000-0000-4000-8000-0000000000c2','Forbidden',1)$$,
 '42501',NULL,'contributor cannot insert BOM');
WITH changed AS (UPDATE public.product_bom SET quantity_per_unit=2 WHERE product_id='b5500000-0000-4000-8000-0000000000c1' RETURNING 1) SELECT is(count(*)::int,0,'contributor cannot update BOM') FROM changed;
WITH changed AS (DELETE FROM public.product_bom WHERE product_id='b5500000-0000-4000-8000-0000000000c1' RETURNING 1) SELECT is(count(*)::int,0,'contributor cannot delete BOM') FROM changed;
SELECT ok(NOT has_table_privilege('authenticated','public.product_bom','TRUNCATE'),'shared client cannot truncate BOM');

RESET ROLE;
SET LOCAL request.jwt.claim.sub = 'b5500000-0000-4000-8000-000000000001';
SET LOCAL ROLE authenticated;
SELECT lives_ok($$INSERT INTO public.product_bom(product_id,component_product_id,component_name,quantity_per_unit)
 VALUES ('b5500000-0000-4000-8000-0000000000c1','b5500000-0000-4000-8000-0000000000c2','Admin component',1)$$,'admin can insert BOM');
WITH changed AS (UPDATE public.product_bom SET quantity_per_unit=2 WHERE component_name='Admin component' AND product_id='b5500000-0000-4000-8000-0000000000c1' RETURNING 1) SELECT is(count(*)::int,1,'admin can update BOM') FROM changed;
WITH changed AS (DELETE FROM public.product_bom WHERE component_name='Admin component' AND product_id='b5500000-0000-4000-8000-0000000000c1' RETURNING 1) SELECT is(count(*)::int,1,'admin can delete BOM') FROM changed;

RESET ROLE;
SET LOCAL request.jwt.claim.sub = 'b5500000-0000-4000-8000-000000000003';
SET LOCAL ROLE authenticated;
SELECT ok(NOT public.can_read_product_builder_reference_v1(),'unprivileged account cannot read references');
SELECT is((SELECT count(*)::int FROM public.products WHERE sku='PB-RLS-INT'),0,'unprivileged account cannot read internal SKU');
RESET ROLE;
SET LOCAL ROLE anon;
SELECT is((SELECT count(*)::int FROM public.products WHERE sku='PB-RLS-INT'),0,'anonymous cannot read internal SKU');
RESET ROLE;
SELECT * FROM finish();
ROLLBACK;
