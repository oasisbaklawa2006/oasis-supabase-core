-- Extend reviewed catalogue draft approval with the Product Builder v1 fields from Core #726.
-- Payload section `product_builder` (all keys optional; absent/empty keeps the current value):
--   usage_scope, storage_modes[], dietary_type, order_moq_value/order_moq_uom,
--   dispatch_min_qty/dispatch_min_uom, gross_weight_per_pack_kg, gross_carton_weight_kg
--   (explicit value marks the weight as overridden), hamper_billing_mode, carton_fitment_code
--   (resolves to the ACTIVE fitment version only; pending/unknown codes are rejected).
-- Existing function signature, SECURITY DEFINER/search_path and service_role-only ACL are unchanged.
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

CREATE OR REPLACE FUNCTION public.catalogue_apply_product_builder_fields_v1(
  p_product_id uuid,
  p_payload jsonb
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pb jsonb := p_payload -> 'product_builder';
  v_fitment_code text;
  v_fitment_id uuid;
  v_modes text[];
  v_gross_carton numeric;
BEGIN
  IF v_pb IS NULL OR jsonb_typeof(v_pb) <> 'object' THEN
    RETURN;
  END IF;

  IF v_pb ? 'storage_modes' AND jsonb_typeof(v_pb -> 'storage_modes') <> 'array' THEN
    RAISE EXCEPTION 'PRODUCT_BUILDER_STORAGE_MODES_NOT_ARRAY' USING ERRCODE = '22023';
  END IF;
  IF jsonb_typeof(v_pb -> 'storage_modes') = 'array' THEN
    SELECT array_agg(DISTINCT m ORDER BY m) INTO v_modes
    FROM jsonb_array_elements_text(v_pb -> 'storage_modes') m;
  END IF;

  v_fitment_code := nullif(btrim(v_pb ->> 'carton_fitment_code'), '');
  IF v_fitment_code IS NOT NULL THEN
    SELECT f.id INTO v_fitment_id
    FROM public.carton_fitments f
    WHERE f.fitment_code = v_fitment_code AND f.status = 'active';
    IF v_fitment_id IS NULL THEN
      RAISE EXCEPTION 'PRODUCT_BUILDER_FITMENT_NOT_ACTIVE: %', v_fitment_code USING ERRCODE = '22023';
    END IF;
  END IF;

  v_gross_carton := nullif(btrim(v_pb ->> 'gross_carton_weight_kg'), '')::numeric;

  UPDATE public.products p
  SET
    usage_scope = coalesce(nullif(btrim(v_pb ->> 'usage_scope'), ''), p.usage_scope),
    storage_modes = coalesce(v_modes, p.storage_modes),
    dietary_type = coalesce(nullif(btrim(v_pb ->> 'dietary_type'), ''), p.dietary_type),
    order_moq_value = coalesce(nullif(btrim(v_pb ->> 'order_moq_value'), '')::numeric, p.order_moq_value),
    order_moq_uom = coalesce(nullif(btrim(v_pb ->> 'order_moq_uom'), ''), p.order_moq_uom),
    dispatch_min_qty = coalesce(nullif(btrim(v_pb ->> 'dispatch_min_qty'), '')::numeric, p.dispatch_min_qty),
    dispatch_min_uom = coalesce(nullif(btrim(v_pb ->> 'dispatch_min_uom'), ''), p.dispatch_min_uom),
    gross_weight_per_pack_kg = coalesce(nullif(btrim(v_pb ->> 'gross_weight_per_pack_kg'), '')::numeric, p.gross_weight_per_pack_kg),
    gross_carton_weight_kg = coalesce(v_gross_carton, p.gross_carton_weight_kg),
    gross_carton_weight_overridden = (v_gross_carton IS NOT NULL) OR p.gross_carton_weight_overridden,
    hamper_billing_mode = coalesce(nullif(btrim(v_pb ->> 'hamper_billing_mode'), ''), p.hamper_billing_mode),
    carton_fitment_id = coalesce(v_fitment_id, p.carton_fitment_id)
  WHERE p.id = p_product_id;
END;
$$;
REVOKE ALL ON FUNCTION public.catalogue_apply_product_builder_fields_v1(uuid, jsonb) FROM PUBLIC, anon, authenticated;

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
        p_payload #>> '{identity,description}',
        p_payload #>> '{identity,short_description}'
      ),
      p_payload #>> '{identity,main_department}',
      nullif(p_payload #>> '{identity,production_department}', ''),
      p_payload #>> '{pricing,hsn}',
      nullif(p_payload #>> '{pricing,gst_rate}', '')::numeric,
      nullif(p_payload #>> '{pricing,gst_rate}', '')::numeric,
      nullif(p_payload #>> '{pricing,mrp}', '')::numeric,
      nullif(p_payload #>> '{pricing,b2b_price}', '')::numeric,
      nullif(p_payload #>> '{pricing,bulk_price}', '')::numeric,
      nullif(p_payload #>> '{pricing,wholesale_price}', '')::numeric,
      nullif(p_payload #>> '{pricing,wholesale_price}', '')::numeric,
      p_payload #>> '{uom,primary_uom}',
      true,
      false,
      coalesce(
        p_payload #>> '{packing,pack_preview}',
        p_payload #>> '{packing,primary_pack_type}'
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
        p_payload #>> '{identity,description}',
        p_payload #>> '{identity,short_description}',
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
      mrp = coalesce(nullif(p_payload #>> '{pricing,mrp}', '')::numeric, mrp),
      price_b2b = coalesce(nullif(p_payload #>> '{pricing,b2b_price}', '')::numeric, price_b2b),
      price_bulk = coalesce(nullif(p_payload #>> '{pricing,bulk_price}', '')::numeric, price_bulk),
      price_wholesale = coalesce(nullif(p_payload #>> '{pricing,wholesale_price}', '')::numeric, price_wholesale),
      wholesale_price = coalesce(nullif(p_payload #>> '{pricing,wholesale_price}', '')::numeric, wholesale_price),
      uom = coalesce(p_payload #>> '{uom,primary_uom}', uom),
      pack_size = coalesce(
        p_payload #>> '{packing,pack_preview}',
        p_payload #>> '{packing,primary_pack_type}',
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
