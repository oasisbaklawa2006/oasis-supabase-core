-- Contract for 20261217120000_p001_order_pack_conversion.sql
BEGIN;
SELECT no_plan();
SET LOCAL session_replication_role = replica;
INSERT INTO auth.users(id,email) VALUES
 ('d0010000-0000-4000-8000-000000000001','p001-admin@test.invalid'),
 ('d0010000-0000-4000-8000-000000000002','p001-inactive@test.invalid');
INSERT INTO public.users(id,role,name,is_active) VALUES
 ('d0010000-0000-4000-8000-000000000001','ADMIN','P001 admin',true),
 ('d0010000-0000-4000-8000-000000000002','ADMIN','P001 inactive',false);
SET LOCAL session_replication_role = origin;
INSERT INTO public.products(id,name,category,sku,hsn_code,production_department,is_active,kg_per_primary_pack,grams_per_piece,weight_per_pc_grams)
VALUES
 ('d0010000-0000-4000-8000-000000000011','P001 pack','sweets','P001-PACK','1905','arabic_sweets',true,0.5,20,99),
 ('d0010000-0000-4000-8000-000000000012','P001 missing','sweets','P001-MISSING','1905','arabic_sweets',true,0,20,NULL);
ALTER TABLE public.orders DISABLE TRIGGER trg_orders_historical_legacy_erp_origin;
INSERT INTO public.orders(id,order_number,tracking_token,order_origin)
VALUES ('d0010000-0000-4000-8000-000000000021','P001-SO','p001-token','LEGACY_ERP');
INSERT INTO public.order_items(id,order_id,product_id,quantity,pack_size)
VALUES ('d0010000-0000-4000-8000-000000000031','d0010000-0000-4000-8000-000000000021','d0010000-0000-4000-8000-000000000011',2.4,'kg');
SELECT set_config('request.jwt.claim.sub','d0010000-0000-4000-8000-000000000001',true);
SELECT set_config('request.jwt.claim.role','authenticated',true);
SELECT is((public.resolve_order_pack_conversion_v1('d0010000-0000-4000-8000-000000000011',2.4,'kg')->>'commercial_quantity')::numeric,2.4::numeric,'commercial quantity preserved');
SELECT is(public.resolve_order_pack_conversion_v1('d0010000-0000-4000-8000-000000000011',2.4,'kg')->>'commercial_uom','kg','commercial UOM preserved');
SELECT is((public.resolve_order_pack_conversion_v1('d0010000-0000-4000-8000-000000000011',2.4,'kg')->>'primary_pack_count')::numeric,5::numeric,'round packs up');
SELECT is((public.resolve_order_pack_conversion_v1('d0010000-0000-4000-8000-000000000011',2.4,'kg')->>'manufacturing_quantity_kg')::numeric,2.5::numeric,'manufacturing kg');
SELECT is((public.resolve_order_pack_conversion_v1('d0010000-0000-4000-8000-000000000011',2.4,'kg')->>'rounding_variance_kg')::numeric,0.1::numeric,'rounding variance');
SELECT is(public.resolve_order_pack_conversion_v1('d0010000-0000-4000-8000-000000000012',2.4,'kg')->>'conversion_status','MISSING_PACK_WEIGHT','missing pack is explicit');
SELECT is((SELECT qty_in_kg FROM public.resolve_order_qty_to_kg('d0010000-0000-4000-8000-000000000012',50,'pcs')),1::numeric,'canonical grams alone resolves');
SELECT is((SELECT qty_in_kg FROM public.resolve_order_qty_to_kg('d0010000-0000-4000-8000-000000000011',50,'pcs')),1::numeric,'canonical grams take precedence');
SELECT is((SELECT qty_in_kg FROM public.resolve_order_qty_to_kg('d0010000-0000-4000-8000-000000000012',2,'box')),NULL::numeric,'no invented box conversion');
SELECT lives_ok($$select public.reserve_rgs_stock('P001-R','d0010000-0000-4000-8000-000000000021','d0010000-0000-4000-8000-000000000011','P001-PACK',2.4,'B2B','p001-corr','normal','FINISHED_GOODS',null,null,'b2b','order_item:d0010000-0000-4000-8000-000000000031')$$,'reserve converted packs');
SELECT is((SELECT requested_qty FROM public.inventory_reservations WHERE correlation_id='p001-corr'),5::numeric,'RGS requests five packs');
SELECT lives_ok($$select public.reserve_rgs_stock('P001-R','d0010000-0000-4000-8000-000000000021','d0010000-0000-4000-8000-000000000011','P001-PACK',2.4,'B2B','p001-corr','normal','FINISHED_GOODS',null,null,'b2b','order_item:d0010000-0000-4000-8000-000000000031')$$,'identical commercial replay');
SELECT throws_ok($$select public.reserve_rgs_stock('P001-R','d0010000-0000-4000-8000-000000000021','d0010000-0000-4000-8000-000000000011','P001-PACK',2.3,'B2B','p001-corr','normal','FINISHED_GOODS',null,null,'b2b','order_item:d0010000-0000-4000-8000-000000000031')$$,'23505','RESERVATION_CORRELATION_CONFLICT','changed replay rejected');
SELECT throws_ok($$update public.inventory_reservations set requested_qty=6 where correlation_id='p001-corr'$$,'23514','FACTORY_ORDER_LINE_BINDING_MISMATCH','six packs rejected');
SELECT lives_ok($$select public.create_production_shortage_demand((select id from public.inventory_reservations where correlation_id='p001-corr'),'ARABIC_SWEETS','normal','p001-job')$$,'route shortage');
SELECT is((SELECT assigned_qty FROM public.production_jobs WHERE correlation_id='p001-job'),2.5::numeric,'production receives kg');
-- Simulate a completed job in the rollback-only fixture.
SET LOCAL session_replication_role = replica;
UPDATE public.production_jobs SET status='completed', locked=true, produced_qty=2.5 WHERE correlation_id='p001-job';
SET LOCAL session_replication_role = origin;
SELECT throws_ok($$select public.dispatch_production_to_rgs((select id from public.production_jobs where correlation_id='p001-job'),2.4,'p001-fraction')$$,
  '22023','PRODUCTION_DISPATCH_REQUIRES_WHOLE_PACKS','fractional packs cannot enter RGS');
SELECT lives_ok($$select public.submit_production_day_end('ARABIC_SWEETS',current_date,null,null,'p001-day-before')$$,
  'record baseline day-end summary');
SELECT lives_ok($$select public.dispatch_production_to_rgs((select id from public.production_jobs where correlation_id='p001-job'),2.5,'p001-transfer')$$,
  'dispatch whole packs from production kg');
SELECT is((SELECT quantity FROM public.production_rgs_transfers WHERE correlation_id='p001-transfer'),5::numeric,'transfer carries five packs');
SELECT lives_ok($$select public.submit_production_day_end('ARABIC_SWEETS',current_date,'Include dispatch',
  (select id from public.production_day_end_signoffs where correlation_id='p001-day-before'),'p001-day-after')$$,
  'record corrected day-end summary');
SELECT is(
  (SELECT (summary->>'goods_handed_to_rgs_today')::numeric FROM public.production_day_end_signoffs WHERE correlation_id='p001-day-after') -
  (SELECT (summary->>'goods_handed_to_rgs_today')::numeric FROM public.production_day_end_signoffs WHERE correlation_id='p001-day-before'),
  2.5::numeric, 'day-end reports five half-kg packs as 2.5 kg');
SELECT set_config('request.jwt.claim.sub','d0010000-0000-4000-8000-000000000002',true);
SELECT throws_ok($$select public.reserve_rgs_stock('P001-X',null,'d0010000-0000-4000-8000-000000000011','P001-PACK',1,'B2B','p001-inactive','normal','FINISHED_GOODS',null,null,'internal',null)$$,'42501','Not authorised to reserve RGS stock','inactive staff denied');
SELECT ok(NOT has_function_privilege('anon','public.reserve_rgs_stock(text,uuid,uuid,text,numeric,text,text,text,text,uuid,uuid,text,text)','EXECUTE'),'anon cannot reserve');
SELECT ok(NOT has_function_privilege('authenticated','public.resolve_order_pack_conversion_v1(uuid,numeric,text)','EXECUTE'),'internal helper is private');
SELECT * FROM finish();
ROLLBACK;
