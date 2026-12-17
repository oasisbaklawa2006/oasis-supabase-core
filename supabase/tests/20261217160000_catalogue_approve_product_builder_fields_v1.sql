-- Contract coverage for 20261217160000_catalogue_approve_product_builder_fields_v1.
begin;
select plan(11);

select has_function('public', 'catalogue_apply_product_builder_fields_v1', array['uuid', 'jsonb'], 'builder field helper exists');
select ok(not has_function_privilege('authenticated', 'public.catalogue_apply_product_builder_fields_v1(uuid, jsonb)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.catalogue_apply_product_builder_fields_v1(uuid, jsonb)', 'EXECUTE'), 'helper is not callable by client roles');
select ok(has_function_privilege('service_role', 'public.catalogue_approve_product_draft_atomic_v1(text, uuid, jsonb, jsonb, text, uuid)', 'EXECUTE'), 'approval keeps its service_role ACL');

insert into auth.users (id, email) values
  ('b4400000-0000-4000-8000-000000000001', 'pbfu-reviewer@example.invalid'),
  ('b4400000-0000-4000-8000-000000000002', 'pbfu-contributor@example.invalid');
insert into public.users (id, role) values
  ('b4400000-0000-4000-8000-000000000001', 'super_admin'),
  ('b4400000-0000-4000-8000-000000000002', 'catalogue_contributor');

insert into public.carton_fitments (id, fitment_code, version, label, length_cm, width_cm, height_cm, empty_carton_weight_kg, pack_code, status)
values ('b4400000-0000-4000-8000-0000000000f1', 'FIT-FU', 1, 'Active', 30, 20, 10, 0.5, 'A1', 'active'),
       ('b4400000-0000-4000-8000-0000000000f2', 'FIT-PEND', 1, 'Pending', 30, 20, 10, 0.5, 'A1', 'pending_approval');

insert into public.catalogue_product_drafts (id, operation, payload, status, submitted_by) values
 ('b4400000-0000-4000-8000-000000000101', 'create', jsonb_build_object(
    'identity', jsonb_build_object('product_name', 'PBFU Create', 'category', 'sweets'),
    'sku_draft', jsonb_build_object('sku', 'PBFU-CREATE'),
    'pricing', jsonb_build_object('hsn', '1905'),
    'product_builder', jsonb_build_object(
      'usage_scope', 'internal_only', 'storage_modes', jsonb_build_array('frozen', 'chilled'),
      'dietary_type', 'vegan', 'order_moq_value', 5, 'order_moq_uom', 'kg',
      'dispatch_min_qty', 2, 'dispatch_min_uom', 'carton', 'gross_weight_per_pack_kg', 1.2,
      'hamper_billing_mode', 'combined_single_line', 'carton_fitment_code', 'FIT-FU')
  ), 'pending_approval', 'b4400000-0000-4000-8000-000000000002'),
 ('b4400000-0000-4000-8000-000000000102', 'create', jsonb_build_object(
    'identity', jsonb_build_object('product_name', 'PBFU Plain', 'category', 'sweets'),
    'sku_draft', jsonb_build_object('sku', 'PBFU-PLAIN'),
    'pricing', jsonb_build_object('hsn', '1905')
  ), 'pending_approval', 'b4400000-0000-4000-8000-000000000002'),
 ('b4400000-0000-4000-8000-000000000103', 'create', jsonb_build_object(
    'identity', jsonb_build_object('product_name', 'PBFU Pending Fit', 'category', 'sweets'),
    'sku_draft', jsonb_build_object('sku', 'PBFU-PENDFIT'),
    'pricing', jsonb_build_object('hsn', '1905'),
    'product_builder', jsonb_build_object('carton_fitment_code', 'FIT-PEND')
  ), 'pending_approval', 'b4400000-0000-4000-8000-000000000002'),
 ('b4400000-0000-4000-8000-000000000104', 'create', jsonb_build_object(
    'identity', jsonb_build_object('product_name', 'PBFU Bad Scope', 'category', 'sweets'),
    'sku_draft', jsonb_build_object('sku', 'PBFU-BADSCOPE'),
    'pricing', jsonb_build_object('hsn', '1905'),
    'product_builder', jsonb_build_object('usage_scope', 'hidden')
  ), 'pending_approval', 'b4400000-0000-4000-8000-000000000002'),
 ('b4400000-0000-4000-8000-000000000105', 'create', jsonb_build_object(
    'identity', jsonb_build_object('product_name', 'PBFU Override', 'category', 'sweets'),
    'sku_draft', jsonb_build_object('sku', 'PBFU-OVERRIDE'),
    'pricing', jsonb_build_object('hsn', '1905'),
    'product_builder', jsonb_build_object('gross_weight_per_pack_kg', 1.2, 'gross_carton_weight_kg', 25)
  ), 'pending_approval', 'b4400000-0000-4000-8000-000000000002');

set local role authenticated;
set local request.jwt.claim.role = 'authenticated';
set local request.jwt.claim.sub = 'b4400000-0000-4000-8000-000000000001';

select lives_ok($$select public.approve_catalogue_product_draft('b4400000-0000-4000-8000-000000000101')$$, 'reviewer approves a draft carrying product_builder fields');
select ok((select p.usage_scope = 'internal_only' and p.visible_in_catalog = false and p.storage_modes = array['chilled', 'frozen']::text[]
    and p.dietary_type = 'vegan' and p.order_moq_value = 5 and p.order_moq_uom = 'kg'
    and p.dispatch_min_qty = 2 and p.dispatch_min_uom = 'carton' and p.gross_weight_per_pack_kg = 1.2
    and p.hamper_billing_mode = 'combined_single_line' and p.carton_fitment_id = 'b4400000-0000-4000-8000-0000000000f1'
  from public.products p where p.sku = 'PBFU-CREATE'), 'approval persisted every product_builder field and resolved the active fitment');

select lives_ok($$select public.approve_catalogue_product_draft('b4400000-0000-4000-8000-000000000102')$$, 'draft without product_builder still approves');
select ok((select p.usage_scope = 'sellable' and p.storage_modes = array['ambient']::text[] and p.dietary_type is null and p.carton_fitment_id is null
  from public.products p where p.sku = 'PBFU-PLAIN'), 'absent product_builder section leaves defaults untouched');

select throws_ok($$select public.approve_catalogue_product_draft('b4400000-0000-4000-8000-000000000103')$$, '22023', null, 'a pending fitment code is rejected');
select throws_ok($$select public.approve_catalogue_product_draft('b4400000-0000-4000-8000-000000000104')$$, '23514', null, 'invalid usage_scope is rejected by the table contract');

select lives_ok($$select public.approve_catalogue_product_draft('b4400000-0000-4000-8000-000000000105')$$, 'override draft approves');
select ok((select p.gross_carton_weight_overridden and p.gross_carton_weight_kg = 25 from public.products p where p.sku = 'PBFU-OVERRIDE'), 'explicit gross carton weight is stored as an override');

reset role;
select * from finish();
rollback;
