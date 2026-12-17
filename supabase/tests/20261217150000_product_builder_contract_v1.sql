-- Contract coverage for 20261217150000_product_builder_contract_v1.
begin;
select plan(34);

-- fixtures (service role, triggers relaxed only for seeding)
select set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
set local session_replication_role = replica;
insert into auth.users(id, email) values
  ('b3300000-0000-4000-8000-000000000001', 'pb-admin@test.invalid'),
  ('b3300000-0000-4000-8000-000000000002', 'pb-author@test.invalid'),
  ('b3300000-0000-4000-8000-000000000003', 'pb-staff@test.invalid')
on conflict (id) do nothing;
insert into public.users(id, role, name, is_active) values
  ('b3300000-0000-4000-8000-000000000001', 'admin', 'PB Admin', true),
  ('b3300000-0000-4000-8000-000000000002', 'catalogue_contributor', 'PB Author', true),
  ('b3300000-0000-4000-8000-000000000003', 'staff', 'PB Staff', true)
on conflict (id) do update set role = excluded.role, is_active = excluded.is_active;
insert into public.permissions (id, permission_key, module_name, permission_name)
values ('b3300000-0000-0000-0000-000000000201', 'catalogue.products.submit', 'catalogue', 'Submit product drafts')
on conflict (permission_key) do nothing;
insert into public.roles (id, role_key, role_name, is_active)
values ('b3300000-0000-0000-0000-000000000202', 'catalogue_contributor', 'Catalogue contributor', true)
on conflict (role_key) do update set is_active = true;
insert into public.role_permission_map (role_id, permission_id)
select r.id, p.id from public.roles r join public.permissions p on p.permission_key = 'catalogue.products.submit'
where r.role_key = 'catalogue_contributor' on conflict (role_id, permission_id) do nothing;
insert into public.products (id, name, category, sku, hsn_code, gst_rate, production_department, is_active, visible_in_catalog, is_catalogue_ready, packs_per_master_carton) values
  ('b3300000-0000-4000-8000-0000000000a1', 'PB Sellable', 'sweets', 'PB-SELL', '2106', 5, 'fusion_sweets', true, true, true, 10),
  ('b3300000-0000-4000-8000-0000000000a2', 'PB Internal', 'sweets', 'PB-INT', '2106', 5, 'fusion_sweets', true, true, true, 10),
  ('b3300000-0000-4000-8000-0000000000a3', 'PB Hamper', 'hampers', 'PB-HAMP', '9999', 18, 'fusion_sweets', true, false, false, null),
  ('b3300000-0000-4000-8000-0000000000a4', 'PB Decor', 'decor', 'PB-DECOR', '9999', 18, 'fusion_sweets', true, false, false, null)
on conflict (id) do nothing;
set local session_replication_role = origin;

-- phase 1: media
select has_column('public', 'product_media', 'audience', 'media audience exists');
select has_column('public', 'product_media', 'slot_type', 'media slot_type exists');
insert into public.product_media(product_id, file_url, type, status) values
  ('b3300000-0000-4000-8000-0000000000a1', 'https://x.invalid/hero.jpg', 'hero_image', 'approved'),
  ('b3300000-0000-4000-8000-0000000000a1', 'https://x.invalid/proof.jpg', 'label_proof', 'approved'),
  ('b3300000-0000-4000-8000-0000000000a1', 'https://x.invalid/raw.jpg', 'hero_image', 'raw');
select is((select audience from public.product_media where file_url = 'https://x.invalid/hero.jpg'), 'consumer_catalogue', 'approved hero is consumer_catalogue');
select is((select audience from public.product_media where file_url = 'https://x.invalid/proof.jpg'), 'internal_only', 'proof-like media is pinned to internal_only');
select is((select audience from public.product_media where file_url = 'https://x.invalid/hero.jpg'), 'consumer_catalogue', 'omitted audience keeps legacy approved-media behaviour');
select is((select slot_type from public.product_media where file_url = 'https://x.invalid/proof.jpg'), 'label_proof', 'proof slot classified');
select throws_ok($$insert into public.product_media(product_id, file_url, type, status, audience) values ('b3300000-0000-4000-8000-0000000000a1', 'https://x.invalid/bad.jpg', 'hero_image', 'approved', 'public')$$, '23514', null, 'unknown audience rejected');

set local role anon;
select is((select count(*)::int from public.product_media where product_id = 'b3300000-0000-4000-8000-0000000000a1'), 1, 'anon sees only approved consumer_catalogue media');
select is((select count(*)::int from public.product_media where audience = 'internal_only'), 0, 'anon cannot read internal_only media');
reset role;

-- phase 2: usage_scope
select has_column('public', 'products', 'usage_scope', 'usage_scope exists');
update public.products set usage_scope = 'internal_only' where id = 'b3300000-0000-4000-8000-0000000000a2';
select is((select visible_in_catalog from public.products where id = 'b3300000-0000-4000-8000-0000000000a2'), false, 'internal_only forces visible_in_catalog false');
select ok(not exists (select 1 from public.published_products_v1() where sku = 'PB-INT'), 'internal_only excluded from storefront projection');
select ok(exists (select 1 from public.published_products_v1() where sku = 'PB-SELL'), 'sellable stays in storefront projection');
select throws_ok($$update public.products set usage_scope = 'hidden' where sku = 'PB-SELL'$$, '23514', null, 'invalid usage_scope rejected');

-- phase 3: taxonomy + fitments (author vs admin)
select ok(exists (select 1 from public.product_taxonomy_options where kind = 'pack_code' and value = 'A1' and status = 'active'), 'pack codes seeded active');
select ok((select count(*) from public.product_taxonomy_options where kind = 'primary_pack_type' and status = 'active') = 15, 'primary pack types seeded');

select set_config('request.jwt.claims', json_build_object('role', 'authenticated', 'sub', 'b3300000-0000-4000-8000-000000000002')::text, true);
set local request.jwt.claim.sub = 'b3300000-0000-4000-8000-000000000002';
set local role authenticated;
select is((select status from public.add_product_taxonomy_option_v1('primary_pack_type', 'Hexa Tin', 'Hexa Tin')), 'pending_approval', 'non-admin taxonomy addition is pending_approval');
select ok(not exists (select 1 from public.product_taxonomy_active_options_v1('primary_pack_type') where value = 'Hexa Tin'), 'pending option kept out of active dropdowns');
select is((select version from public.propose_carton_fitment_v1('FIT-1', 'Fit 1', 30, 20, 10, 0.5, 40, 'A1')), 1, 'author proposes fitment v1 as pending');
select throws_ok($$select public.decide_carton_fitment_v1((select id from public.carton_fitments where fitment_code = 'FIT-1'), true)$$, '42501', 'FITMENT_DECISION_FORBIDDEN', 'author cannot approve fitments');
reset role;

select set_config('request.jwt.claims', json_build_object('role', 'authenticated', 'sub', 'b3300000-0000-4000-8000-000000000001')::text, true);
set local request.jwt.claim.sub = 'b3300000-0000-4000-8000-000000000001';
set local role authenticated;
select is((select status from public.decide_carton_fitment_v1((select id from public.carton_fitments where fitment_code = 'FIT-1' and version = 1), true)), 'active', 'admin approves v1');
reset role;
update public.products set carton_fitment_id = (select id from public.carton_fitments where fitment_code = 'FIT-1' and version = 1) where sku = 'PB-SELL';

set local role authenticated;
select is((select status from public.propose_carton_fitment_v1('FIT-1', 'Fit 1 larger', 40, 20, 10, 0.7, 40, 'A1')), 'pending_approval', 'edit creates a pending version');
reset role;
select is((select carton_fitment_id from public.products where sku = 'PB-SELL'), (select id from public.carton_fitments where fitment_code = 'FIT-1' and version = 1), 'SKU stays on the old version until approval');
set local role authenticated;
select is((select status from public.decide_carton_fitment_v1((select id from public.carton_fitments where fitment_code = 'FIT-1' and version = 2), true)), 'active', 'admin approves v2');
reset role;
select is((select carton_fitment_id from public.products where sku = 'PB-SELL'), (select id from public.carton_fitments where fitment_code = 'FIT-1' and version = 2), 'approval moves pinned SKUs to the new version');

-- review hardening
select throws_ok($$select public.decide_carton_fitment_v1((select id from public.carton_fitments where fitment_code = 'FIT-1' limit 1), null)$$, '22023', 'DECISION_REQUIRED', 'NULL fitment decision is rejected');
select throws_ok($$select public.add_product_taxonomy_option_v1('pack_code', 'A-1', 'bad')$$, '22023', 'TAXONOMY_PACK_CODE_FORMAT', 'pack_code taxonomy values must match fitment format');
select is((select value from public.add_product_taxonomy_option_v1('pack_code', ' z9 ', 'Z9')), 'Z9', 'pack_code is normalised');
select is((select (public.compute_gross_carton_weight_kg_v1(1, 0.0004, 0)) > 0), true, 'tiny positive carton weight is not rounded to zero');
-- gross carton weight: 10 * 1.2 + 0.7 = 12.7
reset role;
update public.products set gross_weight_per_pack_kg = 1.2 where sku = 'PB-SELL';
select is((select gross_carton_weight_kg from public.products where sku = 'PB-SELL'), 12.700, 'gross carton weight computed from pack weight plus empty carton');

-- phase 4: hamper billing
insert into public.product_bom(product_id, component_product_id, component_name, quantity_per_unit, is_primary_food_pack)
values ('b3300000-0000-4000-8000-0000000000a3', 'b3300000-0000-4000-8000-0000000000a1', 'PB Sellable', 1, true),
       ('b3300000-0000-4000-8000-0000000000a3', 'b3300000-0000-4000-8000-0000000000a4', 'PB Decor', 1, false);
set local role authenticated;
select is((select count(*)::int from public.hamper_billing_summary_v1('b3300000-0000-4000-8000-0000000000a3')), 2, 'itemized hamper groups 5% food vs 18% decor');
reset role;
update public.products set hamper_billing_mode = 'combined_single_line' where sku = 'PB-HAMP';
set local role authenticated;
select ok((select gst_rate = 18 and warning = 'COMBINED_SINGLE_LINE_APPLIES_HIGHEST_GST' from public.hamper_billing_summary_v1('b3300000-0000-4000-8000-0000000000a3')), 'combined single line applies highest rate with warning');
reset role;

update public.product_media set audience = 'internal_only' where file_url = 'https://x.invalid/raw.jpg';
update public.product_media set status = 'approved' where file_url = 'https://x.invalid/raw.jpg';
select is((select audience from public.product_media where file_url = 'https://x.invalid/raw.jpg'), 'internal_only', 'status-only approval never promotes internal_only media (superseded by the no-promotion fix)');

-- unknown component GST must never be hidden behind a partial max
reset role;
set local session_replication_role = replica;
insert into public.products (id, name, category, sku, hsn_code, production_department, is_active, visible_in_catalog, is_catalogue_ready)
values ('b3300000-0000-4000-8000-0000000000a5', 'PB No GST', 'decor', 'PB-NOGST', '9999', 'fusion_sweets', true, false, false)
on conflict (id) do nothing;
set local session_replication_role = origin;
update public.products set gst_rate = null, gst_percentage = null where sku = 'PB-NOGST';
insert into public.product_bom(product_id, component_product_id, component_name, quantity_per_unit)
values ('b3300000-0000-4000-8000-0000000000a3', 'b3300000-0000-4000-8000-0000000000a5', 'PB No GST', 1);
set local role authenticated;
select ok((select gst_rate is null and warning = 'INCOMPLETE_COMPONENT_GST_RATE' from public.hamper_billing_summary_v1('b3300000-0000-4000-8000-0000000000a3')), 'combined mode with an unknown component rate returns NULL rate and INCOMPLETE_COMPONENT_GST_RATE');
reset role;

select * from finish();
rollback;
