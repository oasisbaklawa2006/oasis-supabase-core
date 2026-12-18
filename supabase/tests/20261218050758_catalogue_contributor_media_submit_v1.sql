-- Contract for migration 20261218050758_catalogue_contributor_media_submit_v1.sql.
BEGIN;
SELECT plan(15);

-- Synthetic accounts and products exist only inside this transaction.
SET LOCAL session_replication_role = replica;
INSERT INTO auth.users(id,email) VALUES
 ('b5600000-0000-4000-8000-000000000001','pb-media-admin@test.invalid'),
 ('b5600000-0000-4000-8000-000000000002','pb-media-contributor@test.invalid');
INSERT INTO public.users(id,role,name,is_active) VALUES
 ('b5600000-0000-4000-8000-000000000001','super_admin','PB Media Admin',true),
 ('b5600000-0000-4000-8000-000000000002','catalogue_contributor','PB Media Contributor',true);
INSERT INTO public.user_role_map(user_id,role_id)
 SELECT 'b5600000-0000-4000-8000-000000000002',id FROM public.roles
 WHERE role_key='catalogue_contributor';
INSERT INTO public.products(id,name,category,sku,hsn_code,gst_rate,production_department,is_active,visible_in_catalog,is_catalogue_ready,usage_scope) VALUES
 ('b5600000-0000-4000-8000-0000000000a1','PB Media Product','sweets','PB-MEDIA-RLS','2106',5,'fusion_sweets',true,false,false,'internal_only'),
 ('b5600000-0000-4000-8000-0000000000a2','PB Media Component','sweets','PB-MEDIA-COMP','2106',5,'fusion_sweets',true,false,false,'internal_only');
INSERT INTO public.product_bom(product_id,component_product_id,component_name,quantity_per_unit)
 VALUES ('b5600000-0000-4000-8000-0000000000a1','b5600000-0000-4000-8000-0000000000a2','PB Media Component',1);
SET LOCAL session_replication_role = origin;

SET LOCAL request.jwt.claim.sub = 'b5600000-0000-4000-8000-000000000002';
SET LOCAL ROLE authenticated;
SELECT ok(public.has_catalogue_permission('catalogue.media.submit'),'contributor may submit media');
SELECT ok(NOT public.is_catalogue_reviewer(),'contributor cannot review');
SELECT ok(NOT public.has_catalogue_permission('catalogue.bom.submit'),'contributor has no BOM submit grant');
SELECT lives_ok($$INSERT INTO public.catalogue_media_submissions
 (id,source_app,target_table,operation,status,submitted_by,payload) VALUES
 ('b5600000-0000-4000-8000-0000000000b1','catalogue_app','product_media','create','pending_approval',
 'b5600000-0000-4000-8000-000000000002',
 '{"product_id":"b5600000-0000-4000-8000-0000000000a1","type":"lifestyle","file_url":"https://example.invalid/pb-media-rls.jpg","audience":"internal_only","slot_type":"b2b_descriptive"}')$$,
 'contributor submits internal media draft');
SELECT is((SELECT status FROM public.catalogue_media_submissions WHERE id='b5600000-0000-4000-8000-0000000000b1'),'pending_approval','draft pending');
SELECT throws_ok($$SELECT public.approve_catalogue_media_submission('b5600000-0000-4000-8000-0000000000b1')$$,
 'P0001','Catalogue reviewer permission required','contributor cannot approve media');
SELECT throws_ok($$INSERT INTO public.product_bom(product_id,component_product_id,component_name,quantity_per_unit)
 VALUES ('b5600000-0000-4000-8000-0000000000a1','b5600000-0000-4000-8000-0000000000a2','Forbidden',1)$$,
 '42501',NULL,'contributor cannot insert BOM');
WITH changed AS (UPDATE public.product_bom SET quantity_per_unit=2 WHERE product_id='b5600000-0000-4000-8000-0000000000a1' RETURNING 1)
 SELECT is(count(*)::int,0,'contributor cannot update BOM') FROM changed;
WITH changed AS (DELETE FROM public.product_bom WHERE product_id='b5600000-0000-4000-8000-0000000000a1' RETURNING 1)
 SELECT is(count(*)::int,0,'contributor cannot delete BOM') FROM changed;

RESET ROLE;
SET LOCAL request.jwt.claim.sub = 'b5600000-0000-4000-8000-000000000001';
SET LOCAL ROLE authenticated;
SELECT ok(public.is_catalogue_reviewer(),'admin can review');
SELECT lives_ok($$SELECT public.approve_catalogue_media_submission('b5600000-0000-4000-8000-0000000000b1')$$,'admin approves media');
SELECT is((SELECT audience FROM public.product_media WHERE file_url='https://example.invalid/pb-media-rls.jpg'),
 'internal_only','approval preserves internal audience');
SELECT lives_ok($$UPDATE public.product_media SET status='pending_approval' WHERE file_url='https://example.invalid/pb-media-rls.jpg';
 UPDATE public.product_media SET status='approved' WHERE file_url='https://example.invalid/pb-media-rls.jpg'$$,'status-only reapproval');
SELECT is((SELECT audience FROM public.product_media WHERE file_url='https://example.invalid/pb-media-rls.jpg'),
 'internal_only','status change preserves internal audience');
SELECT is((SELECT status FROM public.catalogue_media_submissions WHERE id='b5600000-0000-4000-8000-0000000000b1'),
 'approved','draft marked approved');
RESET ROLE;
SELECT * FROM finish();
ROLLBACK;
