-- Two catalogue gaps found while testing AI Studio's product editor.
--
-- 1. A plain admin could not propose a price or MOQ. Only the two submit
--    permissions are granted. Admin gains no approval permission, so a super admin
--    still approves whatever an admin proposes.
-- 2. Approving a product draft ignored its net weight unless the pack content was
--    itself a weight, so a changed weight was silently lost.

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

INSERT INTO public.permissions (permission_key, module_name, permission_name)
VALUES
  ('catalogue.pricing.submit', 'catalogue', 'Submit catalogue pricing'),
  ('catalogue.moq.submit', 'catalogue', 'Submit catalogue MOQ')
ON CONFLICT (permission_key) DO NOTHING;

INSERT INTO public.role_permission_map (role_id, permission_id)
SELECT r.id, p.id
FROM public.roles r
JOIN public.permissions p ON p.permission_key IN ('catalogue.pricing.submit', 'catalogue.moq.submit')
WHERE r.role_key = 'admin'
ON CONFLICT (role_id, permission_id) DO NOTHING;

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
  v_weight_text text := btrim(p_payload #>> '{packing,net_weight_g}');
  v_content_unit text := p_payload #>> '{packing,content_quantity,unit}';
BEGIN
  -- Net weight the reviewer approved. Typed weight content (g or kg) has already set
  -- net_weight_grams in the same transaction and stays the authority; otherwise the
  -- draft's explicit net weight is applied. Blank, zero or non-numeric values change nothing.
  IF v_content_unit IN ('g', 'kg') THEN
    UPDATE public.products p SET net_weight_g = p.net_weight_grams WHERE p.id = p_product_id;
  ELSIF v_weight_text ~ '^[0-9]+(\.[0-9]+)?$' THEN
    UPDATE public.products p
    SET net_weight_grams = v_weight_text::numeric, net_weight_g = v_weight_text::numeric
    WHERE p.id = p_product_id AND v_weight_text::numeric > 0;
  END IF;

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
