-- Approved Category 1 menu imports keep their operational details and get a real SKU.
--
-- Approving an imported product draft left it with a DRAFT- SKU (which the publish gate refuses), dropped shelf
-- life, storage, piece and gross weight and MOQ, and created no B2B price or MOQ rule. This adds one trigger that
-- runs in the approval transaction, for new products from drafts marked category1_import only.
--
-- Price and MOQ are NOT published: they become ordinary pending drafts that a reviewer approves as before.
-- This migration changes no product, price, MOQ or draft.

insert into public.sku_code_rules (code_type, code, label, sort_order) values
  ('division', 'AS', 'Arabic Sweets', 10), ('division', 'CH', 'Chocolate', 20), ('division', 'FS', 'Fusion Sweets', 30),
  ('division', 'FR', 'Frozen', 40), ('division', 'GF', 'Gifting', 50), ('division', 'SN', 'Snacks & Pantry', 60),
  ('division', 'PK', 'Packaging', 70),
  ('category', 'BKL', 'Baklawa', 10), ('category', 'FUS', 'Fusion Sweets', 20), ('category', 'DAT', 'Dates', 30),
  ('category', 'CHO', 'Chocolate', 40), ('category', 'DRG', 'Chocolate Dragees', 41), ('category', 'HMP', 'Hamper', 50),
  ('category', 'FRZ', 'Frozen', 60), ('category', 'NUT', 'Nuts & Mixes', 80), ('category', 'CKY', 'Cookies', 90),
  ('category', 'HNY', 'Honey', 100), ('category', 'TEA', 'Tea', 110), ('category', 'NMK', 'Namkeens', 120),
  ('category', 'RTP', 'Ready Packs', 130), ('category', 'PKG', 'Packing & Decoration', 140),
  ('subcategory', 'ASS', 'Assorted', 10),
  ('packaging', 'LOOSE', 'Loose', 10), ('packaging', 'RBOX', 'Rigid / Gift Box', 50), ('packaging', 'BULK', 'Bulk Pack', 100)
on conflict (code_type, code) do nothing;

create function public.catalogue_apply_import_fields_v1()
returns trigger
language plpgsql
security definer
set search_path to 'pg_catalog', 'public', 'pg_temp'
as $function$
declare
  p jsonb := new.payload;
  v_product public.products%rowtype;
  v_division text := upper(btrim(p #>> '{sku_draft,codes,division_code}'));
  v_category text := upper(btrim(p #>> '{sku_draft,codes,category_code}'));
  v_subcategory text := upper(btrim(p #>> '{sku_draft,codes,subcategory_code}'));
  v_packaging text := upper(btrim(p #>> '{sku_draft,codes,packaging_code}'));
  v_sku text;
  v_uom text;
  v_gst numeric := (nullif(btrim(p #>> '{pricing,gst_rate}'), ''))::numeric;
  v_price numeric := (nullif(btrim(p #>> '{pricing,b2b_price}'), ''))::numeric;
  v_moq numeric := (nullif(btrim(p #>> '{moq,moq_value}'), ''))::numeric;
  v_moq_uom text := nullif(btrim(p #>> '{moq,moq_uom}'), '');
  v_step numeric := (nullif(btrim(p #>> '{moq,increment_value}'), ''))::numeric;
begin
  select * into v_product from public.products where id = new.target_record_id for update;
  if not found then
    return new;
  end if;

  -- A real SKU only when all four codes are active taxonomy; otherwise the DRAFT- SKU stays and publish stays blocked.
  if v_product.sku like 'DRAFT-%'
     and (select count(*) from public.sku_code_rules r
           where r.is_active and (r.code_type, r.code) in (('division', v_division), ('category', v_category),
             ('subcategory', v_subcategory), ('packaging', v_packaging))) = 4 then
    -- generate_oasis_sku takes max + 1, so only one approval per prefix at a time.
    perform pg_advisory_xact_lock(hashtextextended(concat_ws('-', v_division, v_category, v_subcategory, v_packaging), 0));
    v_sku := public.generate_oasis_sku(_category_code => v_category, _division_code => v_division,
      _packaging_code => v_packaging, _subcategory_code => v_subcategory);
  end if;

  update public.products t set
    sku = coalesce(v_sku, t.sku),
    sku_locked = t.sku_locked or v_sku is not null,
    division_code = case when v_sku is null then t.division_code else v_division end,
    category_code = case when v_sku is null then t.category_code else v_category end,
    subcategory_code = case when v_sku is null then t.subcategory_code else v_subcategory end,
    packaging_code = case when v_sku is null then t.packaging_code else v_packaging end,
    shelf_life_days = coalesce((nullif(btrim(p #>> '{compliance,shelf_life_days}'), ''))::numeric::integer, t.shelf_life_days),
    storage_instructions = coalesce(nullif(btrim(p #>> '{compliance,storage_instructions}'), ''), t.storage_instructions),
    weight_per_pc_grams = coalesce((nullif(btrim(p #>> '{uom,approx_piece_weight_g}'), ''))::numeric, t.weight_per_pc_grams),
    gross_weight_grams = coalesce((nullif(btrim(p #>> '{packing,gross_weight_g}'), ''))::numeric::integer, t.gross_weight_grams),
    moq_value = coalesce(v_moq, t.moq_value),
    moq_uom = coalesce(v_moq_uom, t.moq_uom),
    increment_value = coalesce(v_step, t.increment_value)
  where t.id = new.target_record_id;

  v_uom := coalesce(nullif(btrim(p #>> '{uom,b2b_uom}'), ''), nullif(btrim(p #>> '{uom,primary_uom}'), ''));
  if v_price > 0 and v_gst is not null and v_uom is not null then
    insert into public.catalogue_pricing_drafts (operation, payload, submitted_by)
    values ('create', jsonb_build_object('scope', 'product_pricing_rule', 'product_id', new.target_record_id,
      'price_channel', 'b2b', 'price_type', 'fixed_price', 'base_price', v_price, 'calculated_price', v_price,
      'currency', 'INR', 'uom', v_uom, 'gst_rate', v_gst, 'tax_inclusive', false, 'notes', 'From menu import'),
      new.submitted_by);
  end if;
  if v_moq > 0 and v_moq_uom is not null then
    insert into public.catalogue_moq_drafts (operation, payload, submitted_by)
    values ('create', jsonb_strip_nulls(jsonb_build_object('scope', 'product_moq_rule',
      'product_id', new.target_record_id, 'channel', 'b2b', 'moq_value', v_moq, 'moq_uom', v_moq_uom,
      'increment_value', v_step, 'moq_applicable', true, 'notes', 'From menu import')), new.submitted_by);
  end if;
  return new;
end;
$function$;

revoke all on function public.catalogue_apply_import_fields_v1() from public, anon, authenticated;

create trigger trg_catalogue_apply_import_fields_v1
after update of status on public.catalogue_product_drafts
for each row
when (new.status = 'approved' and old.status is distinct from 'approved' and new.operation = 'create'
      and new.target_record_id is not null and new.payload ->> 'category1_import' = 'true')
execute function public.catalogue_apply_import_fields_v1();
