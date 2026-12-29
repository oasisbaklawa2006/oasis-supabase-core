-- Contract for migration 20261231020000_catalogue_approve_reviewed_fields_v1.sql.
begin;
select plan(13);

select ok(not has_function_privilege('authenticated', 'public.catalogue_apply_reviewed_fields_v1(uuid, jsonb)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.catalogue_apply_reviewed_fields_v1(uuid, jsonb)', 'EXECUTE'), 'helper is not callable by client roles');

insert into auth.users (id, email) values
  ('b5500000-0000-4000-8000-000000000001', 'rf-reviewer@example.invalid'),
  ('b5500000-0000-4000-8000-000000000002', 'rf-contributor@example.invalid');
insert into public.users (id, role) values
  ('b5500000-0000-4000-8000-000000000001', 'super_admin'),
  ('b5500000-0000-4000-8000-000000000002', 'catalogue_contributor');

insert into public.products (id, name, category, sku, hsn_code, gst_rate, price_b2b, mrp, pack_size, description, short_name, moq_value, moq_uom, private_label_allowed)
values ('b5500000-0000-4000-8000-0000000000a1', 'RF Existing', 'sweets', 'RF-EXISTING', '2106', 5, 600, 800, '500 g box', 'Real copy', 'Kept', 3, 'kg', true);

insert into public.catalogue_product_drafts (id, operation, target_record_id, payload, status, submitted_by) values
 ('b5500000-0000-4000-8000-000000000101', 'create', null, '{
    "identity": {"product_name": "RF New", "category": "sweets", "subcategory": "Baklawa", "original_name": "RF Short",
                 "description": "Full copy", "short_description": "Short copy"},
    "sku_draft": {"sku": "RF-NEW", "packaging_code": "RBOX"},
    "pricing": {"hsn": "2106", "gst_rate": "5"},
    "compliance": {"shelf_life_days": "90", "frozen_shelf_life_days": 180, "storage_instructions": "Keep cool",
                   "country_of_origin": "India", "allergen_warnings": "Nuts", "allergen_information": null},
    "uom": {"b2b_uom": "kg", "retail_uom": "pc", "approx_piece_weight_g": 25, "pieces_per_kg": 40, "unit_conversion_note": "1 kg = 40 pcs"},
    "packing": {"gross_weight_g": 560, "packs_per_master_carton": 24},
    "moq": {"moq_value": 5, "moq_uom": "kg", "moq_rule_type": "fixed_quantity", "increment_value": 1, "increment_uom": "kg"},
    "ops": {"material_type": "paper", "operational_notes": "Pack flat"},
    "private_label": {"available": true, "moq": 100, "moq_uom": "pc", "cost_per_pc": 4, "setup_cost": 1000},
    "customization": {"available": true, "note": "Ribbon colour", "caution": "Lead time"},
    "bom": {"required": false}
  }'::jsonb, 'pending_approval', 'b5500000-0000-4000-8000-000000000002'),
 ('b5500000-0000-4000-8000-000000000102', 'update', 'b5500000-0000-4000-8000-0000000000a1', '{
    "identity": {"product_name": "RF Existing", "original_name": "", "description": "", "short_description": null},
    "pricing": {"b2b_price": 0, "mrp": "0"},
    "packing": {"pack_preview": "", "primary_pack_type": "NA"},
    "moq": {"moq_value": null, "moq_uom": "pc"},
    "compliance": {"shelf_life_days": "about three months"}
  }'::jsonb, 'pending_approval', 'b5500000-0000-4000-8000-000000000002');

set local role authenticated;
set local request.jwt.claim.role = 'authenticated';
set local request.jwt.claim.sub = 'b5500000-0000-4000-8000-000000000001';
select lives_ok($$select public.approve_catalogue_product_draft('b5500000-0000-4000-8000-000000000101')$$, 'new product approves');
select lives_ok($$select public.approve_catalogue_product_draft('b5500000-0000-4000-8000-000000000102')$$, 'edit with blanks approves');
reset role;

select is(short_name || ' | ' || short_description || ' | ' || subcategory || ' | ' || coalesce(packaging_code, '-'),
  'RF Short | Short copy | Baklawa | -', 'identity values are kept') from public.products where sku = 'RF-NEW';
select is(shelf_life_days || ' | ' || frozen_shelf_life_days || ' | ' || storage_instructions || ' | ' || country_of_origin || ' | ' || allergen_warnings,
  '90 | 180 | Keep cool | India | Nuts', 'storage and label values are kept') from public.products where sku = 'RF-NEW';
select ok(b2b_uom = 'kg' and retail_uom = 'pc' and grams_per_piece = 25 and pcs_per_kg = 40 and unit_conversion_note = '1 kg = 40 pcs',
  'units are kept') from public.products where sku = 'RF-NEW';
select ok(gross_weight_g = 560 and packs_per_master_carton = 24, 'packing values are kept') from public.products where sku = 'RF-NEW';
select ok(moq_value = 5 and moq_uom = 'kg' and moq_rule_type = 'fixed_quantity' and increment_value = 1 and increment_uom = 'kg',
  'minimum order is kept') from public.products where sku = 'RF-NEW';
select ok(material_type = 'paper' and operational_notes = 'Pack flat' and private_label_allowed and private_label_moq = 100
  and private_label_moq_uom = 'pc' and private_label_cost_per_unit = 4 and private_label_upfront_cost = 1000
  and customization_allowed and customization_note = 'Ribbon colour' and customization_caution = 'Lead time',
  'operations, private label and customisation are kept') from public.products where sku = 'RF-NEW';

select ok(price_b2b = 600 and mrp = 800, 'a zero price does not overwrite a price') from public.products where sku = 'RF-EXISTING';
select ok(pack_size = '500 g box' and description = 'Real copy' and short_name = 'Kept', 'blank values do not erase anything')
  from public.products where sku = 'RF-EXISTING';
select ok(moq_value = 3 and moq_uom = 'kg' and private_label_allowed, 'a unit without a quantity and an absent section change nothing')
  from public.products where sku = 'RF-EXISTING';
select is(shelf_life_days, null, 'text is not accepted as a shelf life') from public.products where sku = 'RF-EXISTING';

select * from finish();
rollback;
