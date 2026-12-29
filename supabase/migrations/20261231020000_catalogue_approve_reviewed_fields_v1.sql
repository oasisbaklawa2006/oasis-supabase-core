-- Approval kept only part of what a reviewer saw. This migration writes the rest of the submitted
-- values to the product and stops blanks and zero prices from erasing stored ones.
-- Not covered here: aliases, which have their own governed drafts, and packaging_code, which the
-- Full Editor reads with a default unit that then blocks contributor edits.

CREATE OR REPLACE FUNCTION public.catalogue_apply_reviewed_fields_v1(p_product_id uuid, p_payload jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  -- Blank strings become absent, so a missing value can never erase a stored one.
  v_identity jsonb := coalesce(p_payload -> 'identity', '{}'::jsonb);
  v_compliance jsonb := coalesce(p_payload -> 'compliance', '{}'::jsonb);
  v_uom jsonb := coalesce(p_payload -> 'uom', '{}'::jsonb);
  v_packing jsonb := coalesce(p_payload -> 'packing', '{}'::jsonb);
  v_moq jsonb := coalesce(p_payload -> 'moq', '{}'::jsonb);
  v_ops jsonb := coalesce(p_payload -> 'ops', '{}'::jsonb);
  v_label jsonb := coalesce(p_payload -> 'private_label', '{}'::jsonb);
  v_custom jsonb := coalesce(p_payload -> 'customization', '{}'::jsonb);
  v_positive constant text := '^\s*([0-9]*[1-9][0-9]*(\.[0-9]+)?|[0-9]*\.[0-9]*[1-9][0-9]*)\s*$';
  v_days constant text := '^\s*[0-9]{1,5}\s*$';
  v_moq_value numeric;
  v_step numeric;
  v_piece numeric;
  v_per_kg numeric;
  v_gross numeric;
  v_packs numeric;
BEGIN
  v_moq_value := CASE WHEN v_moq ->> 'moq_value' ~ v_positive THEN (v_moq ->> 'moq_value')::numeric END;
  v_step := CASE WHEN v_moq ->> 'increment_value' ~ v_positive THEN (v_moq ->> 'increment_value')::numeric END;
  v_piece := CASE WHEN v_uom ->> 'approx_piece_weight_g' ~ v_positive THEN (v_uom ->> 'approx_piece_weight_g')::numeric END;
  v_per_kg := CASE WHEN v_uom ->> 'pieces_per_kg' ~ v_positive THEN (v_uom ->> 'pieces_per_kg')::numeric END;
  v_gross := CASE WHEN v_packing ->> 'gross_weight_g' ~ v_positive THEN (v_packing ->> 'gross_weight_g')::numeric END;
  v_packs := CASE WHEN v_packing ->> 'packs_per_master_carton' ~ v_positive THEN (v_packing ->> 'packs_per_master_carton')::numeric END;

  UPDATE public.products p
  SET
    short_name = coalesce(nullif(btrim(v_identity ->> 'original_name'), ''), p.short_name),
    short_description = coalesce(nullif(btrim(v_identity ->> 'short_description'), ''), p.short_description),
    subcategory = coalesce(nullif(btrim(v_identity ->> 'subcategory'), ''), p.subcategory),
    shelf_life_days = coalesce(CASE WHEN v_compliance ->> 'shelf_life_days' ~ v_days THEN (v_compliance ->> 'shelf_life_days')::integer END, p.shelf_life_days),
    frozen_shelf_life_days = coalesce(CASE WHEN v_compliance ->> 'frozen_shelf_life_days' ~ v_days THEN (v_compliance ->> 'frozen_shelf_life_days')::integer END, p.frozen_shelf_life_days),
    post_processing_shelf_life_days = coalesce(CASE WHEN v_compliance ->> 'post_processing_shelf_life_days' ~ v_days THEN (v_compliance ->> 'post_processing_shelf_life_days')::integer END, p.post_processing_shelf_life_days),
    storage_instructions = coalesce(nullif(btrim(v_compliance ->> 'storage_instructions'), ''), p.storage_instructions),
    country_of_origin = coalesce(nullif(btrim(v_compliance ->> 'country_of_origin'), ''), p.country_of_origin),
    label_manufacturer_details = coalesce(nullif(btrim(v_compliance ->> 'label_manufacturer_details'), ''), p.label_manufacturer_details),
    fssai_licence_number = coalesce(nullif(btrim(v_compliance ->> 'fssai_licence_number'), ''), p.fssai_licence_number),
    allergen_warnings = coalesce(
      nullif(btrim(v_compliance ->> 'allergen_information'), ''),
      nullif(btrim(v_compliance ->> 'allergen_warnings'), ''),
      p.allergen_warnings),
    b2b_uom = coalesce(nullif(btrim(v_uom ->> 'b2b_uom'), ''), p.b2b_uom),
    retail_uom = coalesce(nullif(btrim(v_uom ->> 'retail_uom'), ''), p.retail_uom),
    grams_per_piece = coalesce(v_piece, p.grams_per_piece),
    weight_per_pc_grams = coalesce(v_piece, p.weight_per_pc_grams),
    pcs_per_kg = coalesce(v_per_kg, p.pcs_per_kg),
    unit_conversion_note = coalesce(
      nullif(nullif(btrim(v_uom ->> 'unit_conversion_note'), ''), 'Manual conversion required'),
      p.unit_conversion_note),
    gross_weight_g = coalesce(v_gross, p.gross_weight_g),
    gross_weight_grams = coalesce(round(v_gross)::integer, p.gross_weight_grams),
    packs_per_master_carton = coalesce(v_packs, p.packs_per_master_carton),
    moq_value = coalesce(v_moq_value, p.moq_value),
    -- A unit on its own says nothing: it only travels with its quantity.
    moq_uom = coalesce(CASE WHEN v_moq_value IS NOT NULL THEN nullif(btrim(v_moq ->> 'moq_uom'), '') END, p.moq_uom),
    moq_rule_type = coalesce(nullif(btrim(v_moq ->> 'moq_rule_type'), ''), p.moq_rule_type),
    increment_value = coalesce(v_step, p.increment_value),
    increment_uom = coalesce(CASE WHEN v_step IS NOT NULL THEN nullif(btrim(v_moq ->> 'increment_uom'), '') END, p.increment_uom),
    material_type = coalesce(nullif(btrim(v_ops ->> 'material_type'), ''), p.material_type),
    operational_notes = coalesce(nullif(btrim(v_ops ->> 'operational_notes'), ''), p.operational_notes),
    dimensions = coalesce(nullif(btrim(v_ops ->> 'dimensions'), ''), p.dimensions),
    private_label_allowed = coalesce((v_label ->> 'available')::boolean, p.private_label_allowed),
    private_label_moq = coalesce(CASE WHEN v_label ->> 'moq' ~ v_positive THEN (v_label ->> 'moq')::numeric END, p.private_label_moq),
    private_label_moq_uom = coalesce(nullif(btrim(v_label ->> 'moq_uom'), ''), p.private_label_moq_uom),
    private_label_cost_per_unit = coalesce(CASE WHEN v_label ->> 'cost_per_pc' ~ v_positive THEN (v_label ->> 'cost_per_pc')::numeric END, p.private_label_cost_per_unit),
    private_label_upfront_cost = coalesce(CASE WHEN v_label ->> 'setup_cost' ~ v_positive THEN (v_label ->> 'setup_cost')::numeric END, p.private_label_upfront_cost),
    customization_allowed = coalesce((v_custom ->> 'available')::boolean, p.customization_allowed),
    customization_note = coalesce(nullif(btrim(v_custom ->> 'note'), ''), p.customization_note),
    customization_caution = coalesce(nullif(btrim(v_custom ->> 'caution'), ''), p.customization_caution),
    bom_required = coalesce((p_payload #>> '{bom,required}')::boolean, p.bom_required)
  WHERE p.id = p_product_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.catalogue_apply_reviewed_fields_v1(uuid, jsonb) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.catalogue_approve_product_draft_atomic_v1(
  p_draft_table text,
  p_draft_id uuid,
  p_before jsonb,
  p_payload jsonb,
  p_operation text,
  p_target_record_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_after jsonb;
  v_product_id uuid;
  v_intake_barcode text;
  v_claimed_barcode text;
  v_pack_content record;
BEGIN
  IF NOT public.is_catalogue_reviewer() THEN
    RAISE EXCEPTION 'Catalogue reviewer permission required';
  END IF;

  IF p_draft_table <> 'catalogue_product_drafts' THEN
    RAISE EXCEPTION 'Unsupported draft table: %', p_draft_table;
  END IF;

  IF p_operation NOT IN ('create', 'update') THEN
    RAISE EXCEPTION 'Unsupported product draft operation: %', p_operation;
  END IF;

  IF p_operation = 'update' AND p_target_record_id IS NULL THEN
    RAISE EXCEPTION 'Product draft update requires target_record_id';
  END IF;

  -- Reviewer-approved typed content, never inferred from SKU, packaging or cartons.
  SELECT * INTO v_pack_content
    FROM public.catalogue_parse_typed_content_quantity_v1(p_payload);

  v_intake_barcode := public.catalogue_extract_reviewed_intake_barcode(p_payload);

  IF p_operation = 'create' THEN
    IF v_intake_barcode IS NOT NULL THEN
      v_claimed_barcode := public.catalogue_claim_intake_barcode(v_intake_barcode, NULL);
    END IF;

    INSERT INTO public.products (
      sku,
      name,
      category,
      product_class,
      sub_category,
      description,
      department,
      production_department,
      hsn_code,
      gst_rate,
      gst_percentage,
      mrp,
      price_b2b,
      price_bulk,
      price_wholesale,
      wholesale_price,
      uom,
      is_active,
      visible_in_catalog,
      pack_size,
      pcs_per_pack,
      net_weight_grams,
      ingredients,
      allergen_warnings,
      nutrition_facts,
      product_family,
      barcode_sku,
      created_at
    )
    VALUES (
      coalesce(
        nullif(p_payload #>> '{sku_draft,sku}', ''),
        'DRAFT-' || upper(substr(gen_random_uuid()::text, 1, 8))
      ),
      coalesce(p_payload #>> '{identity,product_name}', 'Unnamed Product'),
      coalesce(p_payload #>> '{identity,category}', 'Uncategorized'),
      nullif(btrim(p_payload #>> '{identity,product_class}'), ''),
      p_payload #>> '{identity,subcategory}',
      coalesce(
        nullif(btrim(p_payload #>> '{identity,description}'), ''),
        nullif(btrim(p_payload #>> '{identity,short_description}'), '')
      ),
      p_payload #>> '{identity,main_department}',
      nullif(p_payload #>> '{identity,production_department}', ''),
      p_payload #>> '{pricing,hsn}',
      nullif(p_payload #>> '{pricing,gst_rate}', '')::numeric,
      nullif(p_payload #>> '{pricing,gst_rate}', '')::numeric,
      nullif(nullif(p_payload #>> '{pricing,mrp}', '')::numeric, 0),
      nullif(nullif(p_payload #>> '{pricing,b2b_price}', '')::numeric, 0),
      nullif(nullif(p_payload #>> '{pricing,bulk_price}', '')::numeric, 0),
      nullif(nullif(p_payload #>> '{pricing,wholesale_price}', '')::numeric, 0),
      nullif(nullif(p_payload #>> '{pricing,wholesale_price}', '')::numeric, 0),
      p_payload #>> '{uom,primary_uom}',
      true,
      false,
      coalesce(
        nullif(btrim(p_payload #>> '{packing,pack_preview}'), ''),
        nullif(nullif(btrim(p_payload #>> '{packing,primary_pack_type}'), ''), 'NA')
      ),
      v_pack_content.pcs_per_pack,
      v_pack_content.net_weight_grams,
      p_payload #>> '{compliance,ingredients}',
      p_payload #>> '{compliance,allergen_information}',
      p_payload #>> '{compliance,nutritional_information}',
      coalesce(p_payload #>> '{identity,product_type}', 'General'),
      v_claimed_barcode,
      now()
    )
    RETURNING id INTO v_product_id;
  ELSIF p_operation = 'update' THEN
    IF v_intake_barcode IS NOT NULL THEN
      v_claimed_barcode := public.catalogue_claim_intake_barcode(v_intake_barcode, p_target_record_id);
    END IF;

    UPDATE public.products
    SET
      sku = coalesce(
        nullif(p_payload #>> '{sku_draft,sku}', ''),
        sku
      ),
      name = coalesce(p_payload #>> '{identity,product_name}', name),
      category = coalesce(p_payload #>> '{identity,category}', category),
      product_class = coalesce(nullif(btrim(p_payload #>> '{identity,product_class}'), ''), product_class),
      sub_category = coalesce(p_payload #>> '{identity,subcategory}', sub_category),
      description = coalesce(
        nullif(btrim(p_payload #>> '{identity,description}'), ''),
        nullif(btrim(p_payload #>> '{identity,short_description}'), ''),
        description
      ),
      department = coalesce(p_payload #>> '{identity,main_department}', department),
      production_department = coalesce(
        nullif(p_payload #>> '{identity,production_department}', ''),
        production_department
      ),
      hsn_code = coalesce(p_payload #>> '{pricing,hsn}', hsn_code),
      gst_rate = coalesce(nullif(p_payload #>> '{pricing,gst_rate}', '')::numeric, gst_rate),
      gst_percentage = coalesce(nullif(p_payload #>> '{pricing,gst_rate}', '')::numeric, gst_percentage),
      mrp = coalesce(nullif(nullif(p_payload #>> '{pricing,mrp}', '')::numeric, 0), mrp),
      price_b2b = coalesce(nullif(nullif(p_payload #>> '{pricing,b2b_price}', '')::numeric, 0), price_b2b),
      price_bulk = coalesce(nullif(nullif(p_payload #>> '{pricing,bulk_price}', '')::numeric, 0), price_bulk),
      price_wholesale = coalesce(nullif(nullif(p_payload #>> '{pricing,wholesale_price}', '')::numeric, 0), price_wholesale),
      wholesale_price = coalesce(nullif(nullif(p_payload #>> '{pricing,wholesale_price}', '')::numeric, 0), wholesale_price),
      uom = coalesce(p_payload #>> '{uom,primary_uom}', uom),
      pack_size = coalesce(
        nullif(btrim(p_payload #>> '{packing,pack_preview}'), ''),
        nullif(nullif(btrim(p_payload #>> '{packing,primary_pack_type}'), ''), 'NA'),
        pack_size
      ),
      pcs_per_pack = coalesce(v_pack_content.pcs_per_pack, pcs_per_pack),
      net_weight_grams = coalesce(v_pack_content.net_weight_grams, net_weight_grams),
      ingredients = coalesce(p_payload #>> '{compliance,ingredients}', ingredients),
      allergen_warnings = coalesce(p_payload #>> '{compliance,allergen_information}', allergen_warnings),
      nutrition_facts = coalesce(p_payload #>> '{compliance,nutritional_information}', nutrition_facts),
      product_family = coalesce(p_payload #>> '{identity,product_type}', product_family),
      barcode_sku = coalesce(v_claimed_barcode, barcode_sku)
    WHERE id = p_target_record_id
    RETURNING id INTO v_product_id;

    IF v_product_id IS NULL THEN
      RAISE EXCEPTION 'Target product not found: %', p_target_record_id;
    END IF;
  END IF;

  -- Product Builder v1 fields (Core #726): applied in the same transaction as the product write.
  PERFORM public.catalogue_apply_product_builder_fields_v1(v_product_id, p_payload);
  PERFORM public.catalogue_apply_reviewed_fields_v1(v_product_id, p_payload);

  EXECUTE format(
    'UPDATE public.%I
        SET status = ''approved'',
            target_record_id = $2,
            reviewed_by = auth.uid(),
            reviewed_at = now(),
            review_notes = ''Approved and mapped to public.products'',
            updated_at = now()
      WHERE id = $1',
    p_draft_table
  )
  USING p_draft_id, v_product_id;

  EXECUTE format('SELECT to_jsonb(t) FROM public.%I t WHERE id = $1', p_draft_table)
    USING p_draft_id
    INTO v_after;

  INSERT INTO public.catalogue_approval_audit (
    draft_table,
    draft_id,
    action,
    performed_by,
    payload_snapshot,
    before_snapshot,
    after_snapshot,
    notes
  )
  VALUES (
    p_draft_table,
    p_draft_id,
    'approved',
    auth.uid(),
    p_payload,
    p_before,
    v_after,
    CASE
      WHEN v_claimed_barcode IS NOT NULL THEN
        'Product draft approved with atomic intake_barcode association'
      ELSE
        'Product draft approved and mapped to public.products'
    END
  );

  RETURN jsonb_build_object(
    'ok', true,
    'action', 'approved',
    'draft_table', p_draft_table,
    'draft_id', p_draft_id,
    'target_record_id', v_product_id,
    'intake_barcode', v_claimed_barcode
  );
END;
$$;

REVOKE ALL ON FUNCTION public.catalogue_approve_product_draft_atomic_v1(text, uuid, jsonb, jsonb, text, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.catalogue_approve_product_draft_atomic_v1(text, uuid, jsonb, jsonb, text, uuid) TO service_role;
