-- Extend reviewed catalogue draft approval with the Product Builder v1 fields from Core #726.
-- Payload section `product_builder` (all keys optional; absent/empty keeps the current value):
--   usage_scope, storage_modes[], dietary_type, order_moq_value/order_moq_uom,
--   dispatch_min_qty/dispatch_min_uom, gross_weight_per_pack_kg, gross_carton_weight_kg
--   (explicit value marks the weight as overridden), hamper_billing_mode, carton_fitment_code
--   (or carton_fitment_id; resolves to the ACTIVE fitment version only; pending/unknown are rejected),
--   storage_specs[] ({mode, shelf_life_days, temp_min_c, temp_max_c, handling_instructions}).
-- Media drafts (catalogue_media_submissions) additionally accept `audience` and `slot_type`.
-- BOM drafts remain intentionally unmapped (see approve_catalogue_draft_internal); product_bom
-- flag columns are written directly under the existing staff RLS policy, not via approval.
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
  v_fitment_ref uuid;
  v_spec jsonb;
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
  v_fitment_ref := nullif(btrim(v_pb ->> 'carton_fitment_id'), '')::uuid;
  IF v_fitment_code IS NOT NULL OR v_fitment_ref IS NOT NULL THEN
    SELECT f.id INTO v_fitment_id
    FROM public.carton_fitments f
    WHERE f.status = 'active'
      AND (v_fitment_code IS NULL OR f.fitment_code = v_fitment_code)
      AND (v_fitment_ref IS NULL OR f.id = v_fitment_ref);
    IF v_fitment_id IS NULL THEN
      RAISE EXCEPTION 'PRODUCT_BUILDER_FITMENT_NOT_ACTIVE: %', coalesce(v_fitment_code, v_fitment_ref::text) USING ERRCODE = '22023';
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

  IF v_pb ? 'storage_specs' THEN
    IF jsonb_typeof(v_pb -> 'storage_specs') <> 'array' THEN
      RAISE EXCEPTION 'PRODUCT_BUILDER_STORAGE_SPECS_NOT_ARRAY' USING ERRCODE = '22023';
    END IF;
    FOR v_spec IN SELECT * FROM jsonb_array_elements(v_pb -> 'storage_specs') LOOP
      INSERT INTO public.product_storage_mode_specs
        (product_id, mode, shelf_life_days, temp_min_c, temp_max_c, handling_instructions)
      VALUES (
        p_product_id,
        v_spec ->> 'mode',
        nullif(btrim(v_spec ->> 'shelf_life_days'), '')::integer,
        nullif(btrim(v_spec ->> 'temp_min_c'), '')::numeric,
        nullif(btrim(v_spec ->> 'temp_max_c'), '')::numeric,
        nullif(btrim(v_spec ->> 'handling_instructions'), '')
      )
      ON CONFLICT (product_id, mode) DO UPDATE SET
        shelf_life_days = excluded.shelf_life_days,
        temp_min_c = excluded.temp_min_c,
        temp_max_c = excluded.temp_max_c,
        handling_instructions = excluded.handling_instructions;
    END LOOP;
  END IF;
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

-- Honour an explicit reviewer audience: the legacy status-only approval default (Core #726) must
-- not flip a row the approval path deliberately left internal_only.
CREATE OR REPLACE FUNCTION public.product_media_default_audience_v1()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_slot text;
BEGIN
  IF coalesce(lower(NEW.type), '') ~ '(proof|label|quote|raw|draft|vendor)' THEN
    NEW.audience := 'internal_only';
  ELSIF TG_OP = 'UPDATE'
    AND NEW.status = 'approved' AND OLD.status IS DISTINCT FROM 'approved'
    AND OLD.audience = 'internal_only' AND NEW.audience = 'internal_only'
    AND coalesce(current_setting('app.product_media_audience_explicit', true), '') <> '1' THEN
    NEW.audience := 'consumer_catalogue';
  END IF;
  IF NEW.slot_type IS NULL THEN
    SELECT c.slot_type INTO v_slot FROM public.product_media_classify_v1(NEW.status, NEW.type) c;
    NEW.slot_type := v_slot;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.product_media_default_audience_v1() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.approve_catalogue_draft_internal(
  p_draft_table text,
  p_draft_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $_$
DECLARE
  v_before jsonb;
  v_after jsonb;
  v_status text;
  v_payload jsonb;
  v_operation text;
  v_target_record_id uuid;
  v_product_id uuid;
  v_tag_id uuid;
  v_tag_key text;
  v_tag_label text;
  v_group_slug text;
  v_alias_id uuid;
  v_alias_text text;
  v_canonical_name text;
  v_master_before jsonb;
  v_media_id uuid;
  v_media_type text;
  v_media_file_url text;
  v_media_angle text;
  v_media_alt_text text;
  v_media_audience text;
  v_media_slot_type text;
  v_allowed_media_types text[] := ARRAY[
    'raw_photo', 'hero_image', 'white_background', 'lifestyle', 'closeup',
    'side_angle', 'top_angle', '45_angle', 'hamper_open', 'hamper_closed',
    'video', 'label_image', 'source_pdf_page'
  ];
  v_allowed text[] := ARRAY[
    'catalogue_product_drafts',
    'catalogue_media_submissions',
    'catalogue_alias_drafts',
    'catalogue_bom_drafts',
    'catalogue_moq_drafts',
    'catalogue_pricing_drafts',
    'catalogue_tag_drafts'
  ];
BEGIN
  IF NOT public.is_catalogue_reviewer() THEN
    RAISE EXCEPTION 'Catalogue reviewer permission required';
  END IF;

  IF NOT (p_draft_table = ANY (v_allowed)) THEN
    RAISE EXCEPTION 'Unsupported draft table: %', p_draft_table;
  END IF;

  EXECUTE format('SELECT to_jsonb(t) FROM public.%I t WHERE id = $1 FOR UPDATE', p_draft_table)
    USING p_draft_id
    INTO v_before;

  IF v_before IS NULL THEN
    RAISE EXCEPTION 'Draft not found: %.%', p_draft_table, p_draft_id;
  END IF;

  v_status := v_before ->> 'status';

  IF v_status <> 'pending_approval' THEN
    RAISE EXCEPTION 'Only pending_approval drafts can be approved. Current status: %', v_status;
  END IF;

  v_payload := v_before -> 'payload';
  v_operation := coalesce(v_before ->> 'operation', 'create');

  IF nullif(v_before ->> 'target_record_id', '') IS NOT NULL THEN
    v_target_record_id := (v_before ->> 'target_record_id')::uuid;
  END IF;

  IF p_draft_table = 'catalogue_product_drafts' THEN
    RETURN public.catalogue_approve_product_draft_atomic_v1(
      p_draft_table,
      p_draft_id,
      v_before,
      v_payload,
      v_operation,
      v_target_record_id
    );
  END IF;

  IF p_draft_table = 'catalogue_media_submissions' THEN
    v_product_id := nullif(v_payload ->> 'product_id', '')::uuid;
    IF v_product_id IS NULL THEN
      RAISE EXCEPTION 'Media draft requires product_id in payload';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM public.products p WHERE p.id = v_product_id) THEN
      RAISE EXCEPTION 'Media draft product_id does not reference an existing product: %', v_product_id;
    END IF;

    v_media_angle := nullif(v_payload ->> 'angle', '');
    v_media_alt_text := nullif(v_payload ->> 'alt_text', '');
    v_media_audience := nullif(btrim(v_payload ->> 'audience'), '');
    v_media_slot_type := nullif(btrim(v_payload ->> 'slot_type'), '');
    IF v_media_audience IS NOT NULL AND NOT (v_media_audience = ANY (ARRAY['consumer_catalogue', 'b2b_portal', 'internal_only'])) THEN
      RAISE EXCEPTION 'Unsupported media audience: %', v_media_audience USING ERRCODE = '22023';
    END IF;
    IF v_media_slot_type IS NOT NULL AND NOT (v_media_slot_type = ANY (ARRAY['bateel_hero', 'b2b_descriptive', 'label_proof', 'vendor_quote'])) THEN
      RAISE EXCEPTION 'Unsupported media slot_type: %', v_media_slot_type USING ERRCODE = '22023';
    END IF;
    IF v_media_audience IS NOT NULL THEN
      -- An explicit reviewer audience must survive the legacy status-approval default.
      PERFORM set_config('app.product_media_audience_explicit', '1', true);
    END IF;

    IF v_operation = 'create' THEN
      v_media_type := nullif(btrim(v_payload ->> 'type'), '');
      IF v_media_type IS NULL OR NOT (v_media_type = ANY (v_allowed_media_types)) THEN
        RAISE EXCEPTION 'Unsupported or missing media type: %', coalesce(v_media_type, '(null)');
      END IF;

      v_media_file_url := nullif(btrim(coalesce(v_payload ->> 'file_url', '')), '');
      IF v_media_file_url IS NULL THEN
        RAISE EXCEPTION 'Media create draft requires file_url in payload';
      END IF;

      INSERT INTO public.product_media (product_id, file_url, type, status, angle, alt_text, audience, slot_type)
      VALUES (v_product_id, v_media_file_url, v_media_type, 'approved', v_media_angle, v_media_alt_text,
              coalesce(v_media_audience, 'consumer_catalogue'), v_media_slot_type)
      RETURNING id INTO v_media_id;
    ELSIF v_operation = 'update' THEN
      v_media_type := nullif(btrim(v_payload ->> 'type'), '');
      IF v_media_type IS NULL OR NOT (v_media_type = ANY (v_allowed_media_types)) THEN
        RAISE EXCEPTION 'Unsupported or missing media type: %', coalesce(v_media_type, '(null)');
      END IF;

      IF v_target_record_id IS NULL THEN
        RAISE EXCEPTION 'Media update draft requires target_record_id';
      END IF;

      SELECT to_jsonb(pm.*)
      INTO v_master_before
      FROM public.product_media pm
      WHERE pm.id = v_target_record_id
      FOR UPDATE;

      IF v_master_before IS NULL THEN
        RAISE EXCEPTION 'Media row not found for update: %', v_target_record_id;
      END IF;

      IF (v_master_before ->> 'product_id')::uuid IS DISTINCT FROM v_product_id THEN
        RAISE EXCEPTION 'Media update payload product_id does not match target row';
      END IF;

      v_media_file_url := nullif(btrim(v_payload ->> 'file_url'), '');

      UPDATE public.product_media pm
      SET
        file_url = coalesce(v_media_file_url, pm.file_url),
        type = v_media_type,
        angle = CASE WHEN v_payload ? 'angle' THEN v_media_angle ELSE pm.angle END,
        alt_text = CASE WHEN v_payload ? 'alt_text' THEN v_media_alt_text ELSE pm.alt_text END,
        audience = coalesce(v_media_audience, pm.audience),
        slot_type = CASE WHEN v_payload ? 'slot_type' THEN v_media_slot_type ELSE pm.slot_type END,
        status = 'approved'
      WHERE pm.id = v_target_record_id
      RETURNING pm.id INTO v_media_id;
    ELSIF v_operation = 'delete_request' THEN
      IF v_target_record_id IS NULL THEN
        RAISE EXCEPTION 'Media delete_request requires target_record_id';
      END IF;

      SELECT to_jsonb(pm.*)
      INTO v_master_before
      FROM public.product_media pm
      WHERE pm.id = v_target_record_id;

      IF v_master_before IS NULL THEN
        RAISE EXCEPTION 'Media row not found for delete_request: %', v_target_record_id;
      END IF;

      IF (v_master_before ->> 'product_id')::uuid IS DISTINCT FROM v_product_id THEN
        RAISE EXCEPTION 'Media delete_request payload product_id does not match target row';
      END IF;

      v_media_id := v_target_record_id;
      DELETE FROM public.product_media WHERE id = v_target_record_id;
    ELSE
      RAISE EXCEPTION 'Unsupported media draft operation: %', v_operation;
    END IF;

    EXECUTE format(
      'UPDATE public.%I
         SET status = ''approved'',
             target_record_id = $2,
             reviewed_by = auth.uid(),
             reviewed_at = now(),
             review_notes = ''Approved and mapped to public.product_media'',
             updated_at = now()
       WHERE id = $1',
      p_draft_table
    )
    USING p_draft_id, v_media_id;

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
      v_payload,
      v_before,
      v_after,
      'Media draft approved and mapped to public.product_media'
    );

    RETURN jsonb_build_object(
      'ok', true,
      'action', 'approved',
      'draft_table', p_draft_table,
      'draft_id', p_draft_id,
      'target_record_id', v_media_id
    );
  END IF;

  IF p_draft_table = 'catalogue_tag_drafts' THEN
    IF coalesce(v_payload ->> 'scope', '') <> 'tag_vocabulary' THEN
      RAISE EXCEPTION 'Unexpected payload scope "%", expected "tag_vocabulary"', coalesce(v_payload ->> 'scope', '');
    END IF;

    IF v_operation = 'update' THEN
      RAISE EXCEPTION 'Tag vocabulary update is not supported; reject or submit create/delete_request';
    END IF;

    IF v_operation NOT IN ('create', 'delete_request') THEN
      RAISE EXCEPTION 'Unsupported tag draft operation: %', v_operation;
    END IF;

    v_tag_label := nullif(btrim(coalesce(v_payload ->> 'tag_label', v_payload ->> 'name')), '');
    IF v_tag_label IS NULL THEN
      RAISE EXCEPTION 'Tag draft requires name or tag_label in payload';
    END IF;

    v_group_slug := public.catalogue_slugify_tag_part(coalesce(v_payload ->> 'group_name', 'general'));
    v_tag_key := nullif(btrim(v_payload ->> 'tag_key'), '');
    IF v_tag_key IS NULL THEN
      v_tag_key := v_group_slug || ':' || public.catalogue_slugify_tag_part(v_tag_label);
    END IF;

    IF v_operation = 'create' THEN
      BEGIN
        INSERT INTO public.product_tags (tag_key, tag_label, is_active, sort_order)
        VALUES (
          v_tag_key,
          v_tag_label,
          coalesce((v_payload ->> 'is_active')::boolean, true),
          coalesce((v_payload ->> 'sort_order')::integer, 0)
        )
        RETURNING id INTO v_tag_id;
      EXCEPTION
        WHEN unique_violation THEN
          SELECT pt.id
          INTO v_tag_id
          FROM public.product_tags pt
          WHERE pt.tag_key = v_tag_key;

          IF v_tag_id IS NULL THEN
            RAISE EXCEPTION 'Tag key conflict but existing row not found: %', v_tag_key;
          END IF;
      END;

      v_target_record_id := v_tag_id;
    ELSE
      IF v_target_record_id IS NULL THEN
        RAISE EXCEPTION 'Tag delete_request requires target_record_id';
      END IF;

      SELECT to_jsonb(pt.*)
      INTO v_master_before
      FROM public.product_tags pt
      WHERE pt.id = v_target_record_id;

      IF v_master_before IS NULL THEN
        RAISE EXCEPTION 'Tag not found for delete_request: %', v_target_record_id;
      END IF;

      IF v_tag_label IS DISTINCT FROM (v_master_before ->> 'tag_label') THEN
        RAISE EXCEPTION 'Tag delete_request payload label does not match target tag row';
      END IF;

      v_tag_id := v_target_record_id;
      DELETE FROM public.product_tags WHERE id = v_target_record_id;
    END IF;

    EXECUTE format(
      'UPDATE public.%I
         SET status = ''approved'',
             target_record_id = $2,
             reviewed_by = auth.uid(),
             reviewed_at = now(),
             review_notes = ''Approved and mapped to public.product_tags'',
             updated_at = now()
       WHERE id = $1',
      p_draft_table
    )
    USING p_draft_id, v_tag_id;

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
      v_payload,
      v_before,
      v_after,
      CASE WHEN v_operation = 'delete_request' THEN 'Tag delete_request approved (public.product_tags)' ELSE 'Tag create approved (public.product_tags)' END
    );

    RETURN jsonb_build_object(
      'ok', true,
      'action', 'approved',
      'draft_table', p_draft_table,
      'draft_id', p_draft_id,
      'target_record_id', v_tag_id,
      'tag_key', v_tag_key
    );
  END IF;

  IF p_draft_table = 'catalogue_alias_drafts' THEN
    IF coalesce(v_payload ->> 'scope', '') <> 'product_alias' THEN
      RAISE EXCEPTION 'Unexpected payload scope "%", expected "product_alias"', coalesce(v_payload ->> 'scope', '');
    END IF;

    BEGIN
      v_product_id := nullif(btrim(v_payload ->> 'product_id'), '')::uuid;
    EXCEPTION
      WHEN invalid_text_representation THEN
        RAISE EXCEPTION 'Alias draft requires valid product_id uuid';
    END;

    IF v_product_id IS NULL THEN
      RAISE EXCEPTION 'Alias draft requires product_id';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM public.products p WHERE p.id = v_product_id) THEN
      RAISE EXCEPTION 'Product not found for alias draft: %', v_product_id;
    END IF;

    v_alias_text := nullif(btrim(coalesce(v_payload ->> 'alias_text', v_payload ->> 'alias')), '');
    IF v_alias_text IS NULL THEN
      RAISE EXCEPTION 'Alias draft requires alias or alias_text in payload';
    END IF;

    v_canonical_name := nullif(btrim(coalesce(v_payload ->> 'canonical_name', v_payload ->> 'product_name')), '');
    IF v_canonical_name IS NULL THEN
      SELECT p.name
      INTO v_canonical_name
      FROM public.products p
      WHERE p.id = v_product_id;
    END IF;

    IF v_canonical_name IS NULL OR btrim(v_canonical_name) = '' THEN
      RAISE EXCEPTION 'Alias draft requires canonical_name or resolvable products.name for product_id %', v_product_id;
    END IF;

    IF v_operation = 'create' THEN
      INSERT INTO public.product_aliases (alias_text, canonical_name, product_id)
      VALUES (v_alias_text, v_canonical_name, v_product_id)
      RETURNING id INTO v_alias_id;

      v_target_record_id := v_alias_id;
    ELSIF v_operation = 'update' THEN
      IF v_target_record_id IS NULL THEN
        RAISE EXCEPTION 'Alias update requires target_record_id';
      END IF;

      SELECT to_jsonb(pa.*)
      INTO v_master_before
      FROM public.product_aliases pa
      WHERE pa.id = v_target_record_id
      FOR UPDATE;

      IF v_master_before IS NULL THEN
        RAISE EXCEPTION 'Alias not found for update: %', v_target_record_id;
      END IF;

      IF (v_master_before ->> 'product_id')::uuid IS DISTINCT FROM v_product_id THEN
        RAISE EXCEPTION 'Alias update payload product_id does not match target row';
      END IF;

      UPDATE public.product_aliases pa
      SET
        alias_text = v_alias_text,
        canonical_name = v_canonical_name,
        product_id = v_product_id
      WHERE pa.id = v_target_record_id
      RETURNING pa.id INTO v_alias_id;
    ELSIF v_operation = 'delete_request' THEN
      IF v_target_record_id IS NULL THEN
        RAISE EXCEPTION 'Alias delete_request requires target_record_id';
      END IF;

      SELECT to_jsonb(pa.*)
      INTO v_master_before
      FROM public.product_aliases pa
      WHERE pa.id = v_target_record_id;

      IF v_master_before IS NULL THEN
        RAISE EXCEPTION 'Alias not found for delete_request: %', v_target_record_id;
      END IF;

      IF (v_master_before ->> 'product_id')::uuid IS DISTINCT FROM v_product_id THEN
        RAISE EXCEPTION 'Alias delete_request payload product_id does not match target row';
      END IF;

      v_alias_id := v_target_record_id;
      DELETE FROM public.product_aliases WHERE id = v_target_record_id;
    ELSE
      RAISE EXCEPTION 'Unsupported alias draft operation: %', v_operation;
    END IF;

    EXECUTE format(
      'UPDATE public.%I
         SET status = ''approved'',
             target_record_id = $2,
             reviewed_by = auth.uid(),
             reviewed_at = now(),
             review_notes = ''Approved and mapped to public.product_aliases'',
             updated_at = now()
       WHERE id = $1',
      p_draft_table
    )
    USING p_draft_id, v_alias_id;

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
      v_payload,
      v_before,
      v_after,
      'Alias draft approved and mapped to public.product_aliases'
    );

    RETURN jsonb_build_object(
      'ok', true,
      'action', 'approved',
      'draft_table', p_draft_table,
      'draft_id', p_draft_id,
      'target_record_id', v_alias_id
    );
  END IF;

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
    'approve_blocked_mapping_not_finalized',
    auth.uid(),
    v_payload,
    v_before,
    NULL,
    'Approval mapping not finalized for this draft type'
  );

  RETURN jsonb_build_object(
    'ok', false,
    'action', 'approve_blocked_mapping_not_finalized',
    'draft_table', p_draft_table,
    'draft_id', p_draft_id,
    'message', 'Approval mapping not finalized for this draft type'
  );
END;
$_$;

REVOKE ALL ON FUNCTION public.approve_catalogue_draft_internal(text, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.approve_catalogue_draft_internal(text, uuid) TO service_role;
