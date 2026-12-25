-- Contract for 20261225100000_catalogue_import_approval_fields_v1.sql
begin;
create extension if not exists pgtap with schema extensions;
select plan(10);

select ok(not has_function_privilege('authenticated', 'public.catalogue_apply_import_fields_v1()', 'EXECUTE'), 'trigger function is not callable by clients');

insert into auth.users (id, email) values ('a1000000-0000-4000-8000-000000000001', 'import-fields@test.local');
insert into public.catalogue_product_drafts (id, operation, payload, submitted_by) values
 ('d1000000-0000-4000-8000-000000000001', 'create', '{"category1_import":true,
   "sku_draft":{"codes":{"division_code":"CH","category_code":"CKY","subcategory_code":"ASS","packaging_code":"BULK"}},
   "uom":{"primary_uom":"kg","approx_piece_weight_g":"12"}, "packing":{"gross_weight_g":1100},
   "compliance":{"shelf_life_days":120,"storage_instructions":"Keep cool"},
   "pricing":{"b2b_price":500,"gst_rate":5}, "moq":{"moq_value":3,"moq_uom":"kg","increment_value":1}}',
  'a1000000-0000-4000-8000-000000000001'),
 ('d1000000-0000-4000-8000-000000000002', 'create', '{"sku_draft":{"codes":{"division_code":"CH","category_code":"CKY","subcategory_code":"ASS","packaging_code":"BULK"}}}',
  'a1000000-0000-4000-8000-000000000001');
insert into public.products (id, sku, name, category, hsn_code) values
 ('b1000000-0000-4000-8000-000000000001', 'DRAFT-AAAA0001', 'Import test cookie', 'Cookies', '19059090'),
 ('b1000000-0000-4000-8000-000000000002', 'DRAFT-AAAA0002', 'Hand entered cookie', 'Cookies', '19059090');

update public.catalogue_product_drafts set status = 'approved', target_record_id = 'b1000000-0000-4000-8000-000000000001' where id = 'd1000000-0000-4000-8000-000000000001';
update public.catalogue_product_drafts set status = 'approved', target_record_id = 'b1000000-0000-4000-8000-000000000002' where id = 'd1000000-0000-4000-8000-000000000002';

select is((select sku from public.products where id = 'b1000000-0000-4000-8000-000000000001'), 'OAS-CH-CKY-ASS-BULK-0001', 'imported product gets a structured SKU');
select is((select shelf_life_days || '|' || storage_instructions from public.products where id = 'b1000000-0000-4000-8000-000000000001'), '120|Keep cool', 'shelf life and storage kept');
select is((select weight_per_pc_grams || '|' || gross_weight_grams from public.products where id = 'b1000000-0000-4000-8000-000000000001'), '12|1100', 'weights kept');
select ok((select moq_value is distinct from 3 from public.products where id = 'b1000000-0000-4000-8000-000000000001'), 'unapproved MOQ is not applied to the product');
select is((select count(*)::int from public.catalogue_pricing_drafts where payload ->> 'product_id' = 'b1000000-0000-4000-8000-000000000001' and status = 'pending_approval'), 1, 'B2B price waits for approval');
select is((select count(*)::int from public.catalogue_moq_drafts where payload ->> 'product_id' = 'b1000000-0000-4000-8000-000000000001' and status = 'pending_approval'), 1, 'B2B MOQ waits for approval');
select is((select count(*)::int from public.product_pricing_rules where product_id = 'b1000000-0000-4000-8000-000000000001'), 0, 'no price is published');
select is((select sku from public.products where id = 'b1000000-0000-4000-8000-000000000002'), 'DRAFT-AAAA0002', 'other drafts are untouched');
select is((select count(*)::int from public.catalogue_pricing_drafts where payload ->> 'product_id' = 'b1000000-0000-4000-8000-000000000002'), 0, 'other drafts create no price draft');
select * from finish();
rollback;
