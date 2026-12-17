-- Product Builder data contract v1 (Core only, additive).
-- Phase 1: product_media audience/slot scoping + anon limited to approved consumer_catalogue media.
-- Phase 2: products.usage_scope (sellable | internal_only) excluded from storefront projections.
-- Phase 3: versioned carton fitments, weights, order MOQ vs dispatch minimum, storage modes,
--          dietary type, and the pending-approval taxonomy option registry.
-- Phase 4: BOM net-content/premade/primary-food-pack/export flags and hamper billing mode.
-- No existing column is dropped or retyped; no existing function signature changes.
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '120s';

-- ---------------------------------------------------------------------------
-- Shared admin predicate (active admin/super_admin only; deactivated accounts fail).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.is_product_builder_admin_v1()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.users u
    WHERE u.id = auth.uid()
      AND u.is_active IS TRUE
      AND u.deleted_at IS NULL
      AND lower(u.role) IN ('admin', 'super_admin')
  );
$$;
REVOKE ALL ON FUNCTION public.is_product_builder_admin_v1() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_product_builder_admin_v1() TO authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Phase 1: product_media audience + slot_type
-- ---------------------------------------------------------------------------
ALTER TABLE public.product_media
  ADD COLUMN IF NOT EXISTS audience text,
  ADD COLUMN IF NOT EXISTS slot_type text;

-- Classification used for the backfill and for inserts that do not state an audience.
-- Fail-closed: anything unapproved, proof-like or quote-like is internal_only.
CREATE OR REPLACE FUNCTION public.product_media_classify_v1(p_status text, p_type text)
RETURNS TABLE (audience text, slot_type text)
LANGUAGE sql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
  SELECT
    CASE
      WHEN coalesce(lower(p_status), '') <> 'approved' THEN 'internal_only'
      WHEN coalesce(lower(p_type), '') ~ '(proof|label|quote|raw|draft|vendor)' THEN 'internal_only'
      ELSE 'consumer_catalogue'
    END,
    CASE
      WHEN coalesce(lower(p_type), '') ~ 'quote' THEN 'vendor_quote'
      WHEN coalesce(lower(p_type), '') ~ '(proof|label)' THEN 'label_proof'
      WHEN coalesce(lower(p_type), '') = 'hero_image' THEN 'bateel_hero'
      ELSE NULL
    END;
$$;
REVOKE ALL ON FUNCTION public.product_media_classify_v1(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.product_media_classify_v1(text, text) TO authenticated, service_role;

UPDATE public.product_media pm
SET audience = (SELECT c.audience FROM public.product_media_classify_v1(pm.status, pm.type) c),
    slot_type = coalesce(pm.slot_type, (SELECT c.slot_type FROM public.product_media_classify_v1(pm.status, pm.type) c))
WHERE pm.audience IS NULL;

ALTER TABLE public.product_media
  ADD CONSTRAINT product_media_audience_check
    CHECK (audience IN ('consumer_catalogue', 'b2b_portal', 'internal_only')),
  ADD CONSTRAINT product_media_slot_type_check
    CHECK (slot_type IS NULL OR slot_type IN ('bateel_hero', 'b2b_descriptive', 'label_proof', 'vendor_quote'));

-- Existing behaviour is preserved for writers that do not know about audience: the default
-- keeps approved media public exactly as before (status still gates anon). Proof/label/quote/
-- raw/vendor-like media is never public, so the trigger pins those types to internal_only.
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
    AND OLD.audience = 'internal_only' AND NEW.audience = 'internal_only' THEN
    -- Legacy approval path (status only) must publish non-sensitive media as it did before
    -- audience existed; backfilled-unapproved rows would otherwise stay hidden after approval.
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

ALTER TABLE public.product_media ALTER COLUMN audience SET DEFAULT 'consumer_catalogue';
ALTER TABLE public.product_media ALTER COLUMN audience SET NOT NULL;
CREATE TRIGGER trg_product_media_default_audience_v1
  BEFORE INSERT OR UPDATE OF audience, type, status ON public.product_media
  FOR EACH ROW EXECUTE FUNCTION public.product_media_default_audience_v1();

-- A row can never be public while unapproved or internal_only, even if an admin edits it.
CREATE INDEX IF NOT EXISTS product_media_audience_status_idx
  ON public.product_media (audience, status);

DROP POLICY IF EXISTS "Public read media" ON public.product_media;
CREATE POLICY "Public read media" ON public.product_media
  FOR SELECT TO anon
  USING (status = 'approved' AND audience = 'consumer_catalogue');

DROP POLICY IF EXISTS "Authenticated read product media" ON public.product_media;
CREATE POLICY "Authenticated read product media" ON public.product_media
  FOR SELECT TO authenticated
  USING (
    (status = 'approved' AND audience IN ('consumer_catalogue', 'b2b_portal'))
    OR public.can_write_product_master()
    OR public.is_catalogue_reviewer()
  );

-- ---------------------------------------------------------------------------
-- Phase 2: usage_scope
-- ---------------------------------------------------------------------------
ALTER TABLE public.products
  ADD COLUMN IF NOT EXISTS usage_scope text NOT NULL DEFAULT 'sellable';
ALTER TABLE public.products
  ADD CONSTRAINT products_usage_scope_check CHECK (usage_scope IN ('sellable', 'internal_only'));

-- internal_only SKUs can sit in hamper BOMs but never in storefront projections:
-- keep the legacy visibility flag consistent for every query that already filters on it.
CREATE OR REPLACE FUNCTION public.enforce_internal_only_not_visible_v1()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NEW.usage_scope = 'internal_only' THEN
    NEW.visible_in_catalog := false;
    NEW.is_catalogue_ready := false;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.enforce_internal_only_not_visible_v1() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER trg_enforce_internal_only_not_visible_v1
  BEFORE INSERT OR UPDATE OF usage_scope, visible_in_catalog, is_catalogue_ready ON public.products
  FOR EACH ROW EXECUTE FUNCTION public.enforce_internal_only_not_visible_v1();

-- Same signature, security attributes and ACL as the live definition; one added predicate.
CREATE OR REPLACE FUNCTION public.published_products_v1()
RETURNS TABLE(
  product_id uuid, sku text, product_name text, short_description text, long_description text,
  category text, subcategory text, hero_image_url text, pack_size text, storage_type text,
  shelf_life text, shelf_life_days integer, lead_time_days integer, dietary_tags text[],
  allergen_warnings text, primary_uom text, created_at timestamp with time zone
)
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
  SELECT
    p.id AS product_id,
    p.sku,
    coalesce(nullif(btrim(p.product_name), ''), p.name) AS product_name,
    nullif(btrim(p.short_description), '') AS short_description,
    nullif(btrim(p.description), '') AS long_description,
    p.category,
    coalesce(nullif(btrim(p.subcategory), ''), nullif(btrim(p.sub_category), '')) AS subcategory,
    coalesce(nullif(btrim(p.hero_image_url), ''), nullif(btrim(p.image_url), '')) AS hero_image_url,
    p.pack_size,
    p.storage_type,
    p.shelf_life,
    p.shelf_life_days,
    p.lead_time_days,
    p.dietary_tags,
    p.allergen_warnings,
    coalesce(nullif(btrim(p.primary_uom), ''), nullif(btrim(p.uom), '')) AS primary_uom,
    p.created_at
  FROM public.products p
  WHERE p.is_active IS TRUE
    AND p.visible_in_catalog IS TRUE
    AND p.is_catalogue_ready IS TRUE
    AND p.usage_scope = 'sellable'
    AND nullif(btrim(p.sku), '') IS NOT NULL
    AND coalesce(nullif(btrim(p.product_name), ''), nullif(btrim(p.name), '')) IS NOT NULL
  ORDER BY coalesce(nullif(btrim(p.product_name), ''), p.name), p.id;
$function$;
REVOKE ALL ON FUNCTION public.published_products_v1() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.published_products_v1() TO anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Phase 3a: product_taxonomy_options (pending_approval workflow)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.product_taxonomy_options (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  kind text NOT NULL CHECK (kind IN (
    'primary_pack_type', 'outer_carton_type', 'carton_fitment', 'pack_code', 'pack_uom', 'category', 'subcategory'
  )),
  value text NOT NULL CHECK (btrim(value) <> '' AND char_length(value) <= 120),
  label text NOT NULL CHECK (btrim(label) <> '' AND char_length(label) <= 160),
  status text NOT NULL DEFAULT 'pending_approval' CHECK (status IN ('active', 'pending_approval', 'rejected')),
  created_by uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  decided_by uuid,
  decided_at timestamptz
);
CREATE UNIQUE INDEX IF NOT EXISTS product_taxonomy_options_kind_value_uq
  ON public.product_taxonomy_options (kind, lower(btrim(value)));

ALTER TABLE public.product_taxonomy_options ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.product_taxonomy_options FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.product_taxonomy_options TO authenticated;
GRANT ALL ON TABLE public.product_taxonomy_options TO service_role;

CREATE POLICY "Active taxonomy options readable by staff" ON public.product_taxonomy_options
  FOR SELECT TO authenticated
  USING (
    public.is_internal_staff(auth.uid()) IS TRUE
    AND (
      status = 'active'
      OR public.has_catalogue_permission('catalogue.products.submit')
      OR public.is_product_builder_admin_v1()
    )
  );
CREATE POLICY "Service role manages taxonomy options" ON public.product_taxonomy_options
  FOR ALL TO service_role USING (true) WITH CHECK (true);

INSERT INTO public.product_taxonomy_options (kind, value, label, status, decided_at)
SELECT 'primary_pack_type', v, v, 'active', now()
FROM unnest(ARRAY['111', '666', '888', 'Box', 'Carton', 'Tray', 'Basket', 'Jar', 'Pouch', 'Tub', 'Packet',
                  'Crystal Box', 'Maapet Container', 'Bag', 'container']) AS v
ON CONFLICT DO NOTHING;
INSERT INTO public.product_taxonomy_options (kind, value, label, status, decided_at)
SELECT 'pack_code', v, v, 'active', now()
FROM unnest(ARRAY['A1', 'A6', 'A8', 'CB', 'FB']) AS v
ON CONFLICT DO NOTHING;

CREATE OR REPLACE FUNCTION public.add_product_taxonomy_option_v1(p_kind text, p_value text, p_label text DEFAULT NULL)
RETURNS public.product_taxonomy_options
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_row public.product_taxonomy_options;
  v_admin boolean;
BEGIN
  IF auth.uid() IS NULL OR public.account_is_deactivated_v1() OR NOT (public.has_catalogue_permission('catalogue.products.submit') OR public.is_product_builder_admin_v1()) THEN
    RAISE EXCEPTION 'TAXONOMY_WRITE_FORBIDDEN' USING ERRCODE = '42501';
  END IF;
  v_admin := public.is_product_builder_admin_v1();
  IF p_kind = 'pack_code' THEN
    p_value := upper(btrim(p_value));
    IF p_value IS NULL OR p_value !~ '^[A-Z0-9_]{1,12}$' THEN
      RAISE EXCEPTION 'TAXONOMY_PACK_CODE_FORMAT' USING ERRCODE = '22023';
    END IF;
  END IF;
  INSERT INTO public.product_taxonomy_options (kind, value, label, status, created_by, decided_by, decided_at)
  VALUES (
    p_kind, btrim(p_value), coalesce(nullif(btrim(p_label), ''), btrim(p_value)),
    CASE WHEN v_admin THEN 'active' ELSE 'pending_approval' END,
    auth.uid(),
    CASE WHEN v_admin THEN auth.uid() END,
    CASE WHEN v_admin THEN now() END
  )
  ON CONFLICT (kind, lower(btrim(value))) DO UPDATE SET value = product_taxonomy_options.value
  RETURNING * INTO v_row;
  RETURN v_row;
END;
$$;
REVOKE ALL ON FUNCTION public.add_product_taxonomy_option_v1(text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.add_product_taxonomy_option_v1(text, text, text) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.decide_product_taxonomy_option_v1(p_id uuid, p_approve boolean)
RETURNS public.product_taxonomy_options
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_row public.product_taxonomy_options;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_product_builder_admin_v1() THEN
    RAISE EXCEPTION 'TAXONOMY_DECISION_FORBIDDEN' USING ERRCODE = '42501';
  END IF;
  IF p_approve IS NULL THEN
    RAISE EXCEPTION 'DECISION_REQUIRED' USING ERRCODE = '22023';
  END IF;
  UPDATE public.product_taxonomy_options
  SET status = CASE WHEN p_approve THEN 'active' ELSE 'rejected' END,
      decided_by = auth.uid(), decided_at = now()
  WHERE id = p_id AND status = 'pending_approval'
  RETURNING * INTO v_row;
  IF v_row.id IS NULL THEN
    RAISE EXCEPTION 'TAXONOMY_OPTION_NOT_PENDING' USING ERRCODE = 'P0002';
  END IF;
  RETURN v_row;
END;
$$;
REVOKE ALL ON FUNCTION public.decide_product_taxonomy_option_v1(uuid, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.decide_product_taxonomy_option_v1(uuid, boolean) TO authenticated, service_role;

-- Global dropdown source: only approved (active) options.
CREATE OR REPLACE FUNCTION public.product_taxonomy_active_options_v1(p_kind text DEFAULT NULL)
RETURNS TABLE (kind text, value text, label text)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT o.kind, o.value, o.label
  FROM public.product_taxonomy_options o
  WHERE o.status = 'active'
    AND (p_kind IS NULL OR o.kind = p_kind)
    AND auth.uid() IS NOT NULL
    AND public.is_internal_staff(auth.uid()) IS TRUE
    AND NOT public.account_is_deactivated_v1()
  ORDER BY o.kind, o.label;
$$;
REVOKE ALL ON FUNCTION public.product_taxonomy_active_options_v1(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.product_taxonomy_active_options_v1(text) TO authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Phase 3b: carton_fitments with versioning
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.carton_fitments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  fitment_code text NOT NULL CHECK (btrim(fitment_code) <> ''),
  version integer NOT NULL DEFAULT 1 CHECK (version >= 1),
  label text NOT NULL,
  length_cm numeric NOT NULL CHECK (length_cm > 0),
  width_cm numeric NOT NULL CHECK (width_cm > 0),
  height_cm numeric NOT NULL CHECK (height_cm > 0),
  empty_carton_weight_kg numeric NOT NULL DEFAULT 0 CHECK (empty_carton_weight_kg >= 0),
  cartons_per_pallet integer CHECK (cartons_per_pallet IS NULL OR cartons_per_pallet > 0),
  pack_code text NOT NULL CHECK (pack_code ~ '^[A-Z0-9_]{1,12}$'),
  status text NOT NULL DEFAULT 'pending_approval'
    CHECK (status IN ('active', 'pending_approval', 'superseded', 'rejected')),
  supersedes_id uuid REFERENCES public.carton_fitments (id),
  created_by uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  decided_by uuid,
  decided_at timestamptz,
  UNIQUE (fitment_code, version)
);
CREATE UNIQUE INDEX IF NOT EXISTS carton_fitments_one_active_per_code_uq
  ON public.carton_fitments (fitment_code) WHERE status = 'active';
CREATE UNIQUE INDEX IF NOT EXISTS carton_fitments_one_pending_per_code_uq
  ON public.carton_fitments (fitment_code) WHERE status = 'pending_approval';

ALTER TABLE public.carton_fitments ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.carton_fitments FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.carton_fitments TO authenticated;
GRANT ALL ON TABLE public.carton_fitments TO service_role;
CREATE POLICY "Staff read carton fitments" ON public.carton_fitments
  FOR SELECT TO authenticated USING (public.is_internal_staff(auth.uid()) IS TRUE);
CREATE POLICY "Service role manages carton fitments" ON public.carton_fitments
  FOR ALL TO service_role USING (true) WITH CHECK (true);

-- SKUs pin one specific fitment version; they inherit its dimensions at read time.
ALTER TABLE public.products
  ADD COLUMN IF NOT EXISTS carton_fitment_id uuid REFERENCES public.carton_fitments (id);

-- Create a fitment (version 1) or propose an edit as a new pending_approval version.
-- Active versions and every SKU pinned to them are never mutated here.
CREATE OR REPLACE FUNCTION public.propose_carton_fitment_v1(
  p_fitment_code text, p_label text, p_length_cm numeric, p_width_cm numeric, p_height_cm numeric,
  p_empty_carton_weight_kg numeric, p_cartons_per_pallet integer, p_pack_code text
)
RETURNS public.carton_fitments
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_prev public.carton_fitments;
  v_active_id uuid;
  v_row public.carton_fitments;
  v_code text := btrim(p_fitment_code);
BEGIN
  IF auth.uid() IS NULL OR public.account_is_deactivated_v1() OR NOT (public.has_catalogue_permission('catalogue.products.submit') OR public.is_product_builder_admin_v1()) THEN
    RAISE EXCEPTION 'FITMENT_WRITE_FORBIDDEN' USING ERRCODE = '42501';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.product_taxonomy_options o
    WHERE o.kind = 'pack_code' AND o.status = 'active' AND upper(o.value) = upper(btrim(p_pack_code))
  ) THEN
    RAISE EXCEPTION 'FITMENT_PACK_CODE_NOT_APPROVED' USING ERRCODE = '22023';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('carton_fitment:' || v_code, 0));
  SELECT * INTO v_prev FROM public.carton_fitments
  WHERE fitment_code = v_code ORDER BY version DESC LIMIT 1;
  SELECT f.id INTO v_active_id FROM public.carton_fitments f WHERE f.fitment_code = v_code AND f.status = 'active';
  IF v_prev.id IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.carton_fitments WHERE fitment_code = v_code AND status = 'pending_approval'
  ) THEN
    RAISE EXCEPTION 'FITMENT_PENDING_VERSION_EXISTS' USING ERRCODE = '23505';
  END IF;
  INSERT INTO public.carton_fitments (
    fitment_code, version, label, length_cm, width_cm, height_cm, empty_carton_weight_kg,
    cartons_per_pallet, pack_code, status, supersedes_id, created_by
  ) VALUES (
    v_code, coalesce(v_prev.version, 0) + 1, btrim(p_label), p_length_cm, p_width_cm, p_height_cm,
    coalesce(p_empty_carton_weight_kg, 0), p_cartons_per_pallet, upper(btrim(p_pack_code)),
    'pending_approval', v_active_id, auth.uid()
  ) RETURNING * INTO v_row;
  RETURN v_row;
END;
$$;
REVOKE ALL ON FUNCTION public.propose_carton_fitment_v1(text, text, numeric, numeric, numeric, numeric, integer, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.propose_carton_fitment_v1(text, text, numeric, numeric, numeric, numeric, integer, text) TO authenticated, service_role;

-- Admin decision. Approval activates the version and moves SKUs pinned to the superseded
-- version onto it in the same transaction; rejection leaves everything untouched.
CREATE OR REPLACE FUNCTION public.decide_carton_fitment_v1(p_fitment_id uuid, p_approve boolean)
RETURNS public.carton_fitments
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_row public.carton_fitments;
  v_active_id uuid;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_product_builder_admin_v1() THEN
    RAISE EXCEPTION 'FITMENT_DECISION_FORBIDDEN' USING ERRCODE = '42501';
  END IF;
  IF p_approve IS NULL THEN
    RAISE EXCEPTION 'DECISION_REQUIRED' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_row FROM public.carton_fitments WHERE id = p_fitment_id FOR UPDATE;
  IF v_row.id IS NULL OR v_row.status <> 'pending_approval' THEN
    RAISE EXCEPTION 'FITMENT_NOT_PENDING' USING ERRCODE = 'P0002';
  END IF;
  IF NOT p_approve THEN
    UPDATE public.carton_fitments SET status = 'rejected', decided_by = auth.uid(), decided_at = now()
    WHERE id = v_row.id RETURNING * INTO v_row;
    RETURN v_row;
  END IF;
  -- The replacement target is whichever version is active now, not the proposal's snapshot.
  SELECT f.id INTO v_active_id FROM public.carton_fitments f
  WHERE f.fitment_code = v_row.fitment_code AND f.status = 'active' FOR UPDATE;
  IF v_active_id IS NOT NULL THEN
    UPDATE public.carton_fitments SET status = 'superseded', decided_at = coalesce(decided_at, now())
    WHERE id = v_active_id;
  END IF;
  UPDATE public.carton_fitments SET status = 'active', decided_by = auth.uid(), decided_at = now()
  WHERE id = v_row.id RETURNING * INTO v_row;
  IF v_active_id IS NOT NULL THEN
    UPDATE public.products SET carton_fitment_id = v_row.id WHERE carton_fitment_id = v_active_id;
  END IF;
  RETURN v_row;
END;
$$;
REVOKE ALL ON FUNCTION public.decide_carton_fitment_v1(uuid, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.decide_carton_fitment_v1(uuid, boolean) TO authenticated, service_role;

-- Pack-code compatibility gate for carton clubbing / dispatch validation callers.
-- Products with no fitment are unconstrained; two different pack codes are rejected.
CREATE OR REPLACE FUNCTION public.assert_pack_codes_compatible_v1(p_product_ids uuid[])
RETURNS void
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_codes text[];
BEGIN
  IF auth.uid() IS NULL OR public.is_internal_staff(auth.uid()) IS NOT TRUE OR public.account_is_deactivated_v1() THEN
    RAISE EXCEPTION 'PACK_CODE_CHECK_FORBIDDEN' USING ERRCODE = '42501';
  END IF;
  SELECT array_agg(DISTINCT f.pack_code ORDER BY f.pack_code) INTO v_codes
  FROM public.products p
  JOIN public.carton_fitments f ON f.id = p.carton_fitment_id
  WHERE p.id = ANY (p_product_ids);
  IF coalesce(cardinality(v_codes), 0) > 1 THEN
    RAISE EXCEPTION 'PACK_CODE_INCOMPATIBLE: %', array_to_string(v_codes, ',') USING ERRCODE = '22023';
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.assert_pack_codes_compatible_v1(uuid[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.assert_pack_codes_compatible_v1(uuid[]) TO authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Phase 3c: weights, order MOQ vs dispatch minimum, storage modes, dietary type
-- ---------------------------------------------------------------------------
ALTER TABLE public.products
  ADD COLUMN IF NOT EXISTS gross_weight_per_pack_kg numeric CHECK (gross_weight_per_pack_kg IS NULL OR gross_weight_per_pack_kg > 0),
  ADD COLUMN IF NOT EXISTS gross_carton_weight_kg numeric CHECK (gross_carton_weight_kg IS NULL OR gross_carton_weight_kg > 0),
  ADD COLUMN IF NOT EXISTS gross_carton_weight_overridden boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS order_moq_value numeric CHECK (order_moq_value IS NULL OR order_moq_value > 0),
  ADD COLUMN IF NOT EXISTS order_moq_uom text,
  ADD COLUMN IF NOT EXISTS dispatch_min_qty numeric CHECK (dispatch_min_qty IS NULL OR dispatch_min_qty > 0),
  ADD COLUMN IF NOT EXISTS dispatch_min_uom text,
  ADD COLUMN IF NOT EXISTS storage_modes text[] NOT NULL DEFAULT ARRAY['ambient']::text[],
  ADD COLUMN IF NOT EXISTS dietary_type text;
ALTER TABLE public.products
  ADD CONSTRAINT products_order_moq_pair_check
    CHECK ((order_moq_value IS NULL) = (nullif(btrim(order_moq_uom), '') IS NULL)),
  ADD CONSTRAINT products_dispatch_min_pair_check
    CHECK ((dispatch_min_qty IS NULL) = (nullif(btrim(dispatch_min_uom), '') IS NULL)),
  ADD CONSTRAINT products_storage_modes_check
    CHECK (cardinality(storage_modes) >= 1 AND storage_modes <@ ARRAY['ambient', 'chilled', 'frozen']::text[]),
  ADD CONSTRAINT products_dietary_type_check
    CHECK (dietary_type IS NULL OR dietary_type IN ('vegetarian', 'vegan', 'contains_egg', 'non_vegetarian'));

-- gross carton weight = carton_qty * gross_weight_per_pack + empty carton weight,
-- unless an explicit override is set. carton_qty is packs_per_master_carton.
CREATE OR REPLACE FUNCTION public.compute_gross_carton_weight_kg_v1(
  p_carton_qty numeric, p_gross_weight_per_pack_kg numeric, p_empty_carton_weight_kg numeric
)
RETURNS numeric
LANGUAGE sql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
  SELECT CASE
    WHEN p_carton_qty IS NULL OR p_carton_qty <= 0 OR p_gross_weight_per_pack_kg IS NULL THEN NULL
    ELSE round(p_carton_qty * p_gross_weight_per_pack_kg + coalesce(p_empty_carton_weight_kg, 0), 6)
  END;
$$;
REVOKE ALL ON FUNCTION public.compute_gross_carton_weight_kg_v1(numeric, numeric, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.compute_gross_carton_weight_kg_v1(numeric, numeric, numeric) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.products_sync_gross_carton_weight_v1()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_empty numeric;
BEGIN
  IF NEW.gross_carton_weight_overridden THEN
    RETURN NEW;
  END IF;
  SELECT f.empty_carton_weight_kg INTO v_empty FROM public.carton_fitments f WHERE f.id = NEW.carton_fitment_id;
  NEW.gross_carton_weight_kg := public.compute_gross_carton_weight_kg_v1(
    NEW.packs_per_master_carton, NEW.gross_weight_per_pack_kg, v_empty
  );
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.products_sync_gross_carton_weight_v1() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER trg_products_sync_gross_carton_weight_v1
  BEFORE INSERT OR UPDATE OF packs_per_master_carton, gross_weight_per_pack_kg, carton_fitment_id,
    gross_carton_weight_overridden, gross_carton_weight_kg ON public.products
  FOR EACH ROW EXECUTE FUNCTION public.products_sync_gross_carton_weight_v1();

-- Per-mode shelf life / temperature range / handling.
CREATE TABLE IF NOT EXISTS public.product_storage_mode_specs (
  product_id uuid NOT NULL REFERENCES public.products (id) ON DELETE CASCADE,
  mode text NOT NULL CHECK (mode IN ('ambient', 'chilled', 'frozen')),
  shelf_life_days integer CHECK (shelf_life_days IS NULL OR shelf_life_days > 0),
  temp_min_c numeric,
  temp_max_c numeric,
  handling_instructions text,
  PRIMARY KEY (product_id, mode),
  CHECK (temp_min_c IS NULL OR temp_max_c IS NULL OR temp_min_c <= temp_max_c)
);
ALTER TABLE public.product_storage_mode_specs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.product_storage_mode_specs FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.product_storage_mode_specs TO authenticated;
GRANT ALL ON TABLE public.product_storage_mode_specs TO service_role;
CREATE POLICY "Staff read storage mode specs" ON public.product_storage_mode_specs
  FOR SELECT TO authenticated USING (public.is_internal_staff(auth.uid()) IS TRUE);
CREATE POLICY "Service role manages storage mode specs" ON public.product_storage_mode_specs
  FOR ALL TO service_role USING (true) WITH CHECK (true);

CREATE OR REPLACE FUNCTION public.product_storage_spec_mode_guard_v1()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.products p WHERE p.id = NEW.product_id AND NEW.mode = ANY (p.storage_modes)) THEN
    RAISE EXCEPTION 'STORAGE_MODE_NOT_ENABLED_ON_PRODUCT' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.product_storage_spec_mode_guard_v1() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER trg_product_storage_spec_mode_guard_v1
  BEFORE INSERT OR UPDATE OF mode, product_id ON public.product_storage_mode_specs
  FOR EACH ROW EXECUTE FUNCTION public.product_storage_spec_mode_guard_v1();

CREATE OR REPLACE FUNCTION public.product_storage_modes_spec_guard_v1()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM public.product_storage_mode_specs s
    WHERE s.product_id = NEW.id AND NOT (s.mode = ANY (NEW.storage_modes))
  ) THEN
    RAISE EXCEPTION 'STORAGE_MODE_HAS_SPEC' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.product_storage_modes_spec_guard_v1() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER trg_product_storage_modes_spec_guard_v1
  BEFORE UPDATE OF storage_modes ON public.products
  FOR EACH ROW EXECUTE FUNCTION public.product_storage_modes_spec_guard_v1();

-- Backfill (existing columns stay authoritative for legacy readers; these are copies).
UPDATE public.products
SET order_moq_value = moq_value, order_moq_uom = btrim(moq_uom)
WHERE order_moq_value IS NULL AND moq_value > 0 AND nullif(btrim(moq_uom), '') IS NOT NULL;

UPDATE public.products
SET storage_modes = ARRAY['frozen']::text[]
WHERE frozen_shelf_life_days IS NOT NULL
   OR coalesce(storage_type, '') ~* 'frozen'
   OR coalesce(temperature_requirement, '') ~* '(frozen|-\s?18)';

-- vegetarian only with positive evidence of an edible family; everything else stays NULL
-- (unclassified, composites such as hampers, goldware, packaging/decoration material).
UPDATE public.products
SET dietary_type = 'vegetarian'
WHERE dietary_type IS NULL
  AND (
    coalesce(product_family, '') IN ('bulk_sweets', 'retail_pack')
    OR coalesce(category, '') ~* '(baklawa|baklava|sweet|nut|dessert|mithai|pastry|ready pack|semi-prepared)'
  )
  AND coalesce(product_family, '') NOT IN ('goldware', 'hampers')
  AND coalesce(category, '') !~* '(packag|decorat|material|gift|hamper)'
  AND coalesce(product_type, '') !~* '(material|packag|hamper)';

-- ---------------------------------------------------------------------------
-- Phase 4: BOM flags + hamper billing
-- ---------------------------------------------------------------------------
ALTER TABLE public.product_bom
  ADD COLUMN IF NOT EXISTS net_content_weight_kg numeric CHECK (net_content_weight_kg IS NULL OR net_content_weight_kg > 0),
  ADD COLUMN IF NOT EXISTS must_be_premade boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS is_primary_food_pack boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS export_material_flag text NOT NULL DEFAULT 'standard',
  ADD COLUMN IF NOT EXISTS tax_hsn_override text,
  ADD COLUMN IF NOT EXISTS tax_gst_rate_override numeric;
ALTER TABLE public.product_bom
  ADD CONSTRAINT product_bom_export_material_flag_check
    CHECK (export_material_flag IN ('standard', 'live_plant', 'artificial_faux')),
  ADD CONSTRAINT product_bom_tax_gst_rate_override_check
    CHECK (tax_gst_rate_override IS NULL OR tax_gst_rate_override IN (0, 0.25, 3, 5, 12, 18, 28));

ALTER TABLE public.products
  ADD COLUMN IF NOT EXISTS hamper_billing_mode text NOT NULL DEFAULT 'itemized_by_gst';
ALTER TABLE public.products
  ADD CONSTRAINT products_hamper_billing_mode_check
    CHECK (hamper_billing_mode IN ('itemized_by_gst', 'combined_single_line'));

-- Billing preview for one hamper. itemized_by_gst: one group per (rate, HSN).
-- combined_single_line: a single group at the highest component rate, with a warning.
-- Effective component rate: explicit override, else 5 for a primary food pack, else the
-- component SKU's own GST rate. Every component keeps its own HSN unless overridden.
CREATE OR REPLACE FUNCTION public.hamper_billing_summary_v1(p_hamper_product_id uuid)
RETURNS TABLE (billing_mode text, gst_rate numeric, hsn_code text, component_count integer, warning text)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_mode text;
BEGIN
  IF auth.uid() IS NULL OR public.is_internal_staff(auth.uid()) IS NOT TRUE OR public.account_is_deactivated_v1() THEN
    RAISE EXCEPTION 'HAMPER_BILLING_FORBIDDEN' USING ERRCODE = '42501';
  END IF;
  SELECT p.hamper_billing_mode INTO v_mode FROM public.products p WHERE p.id = p_hamper_product_id;
  IF v_mode IS NULL THEN
    RAISE EXCEPTION 'HAMPER_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;

  IF v_mode = 'combined_single_line' AND EXISTS (
    SELECT 1 FROM public.product_bom b
    JOIN public.products c ON c.id = b.component_product_id
    WHERE b.product_id = p_hamper_product_id
      AND coalesce(b.tax_gst_rate_override, CASE WHEN b.is_primary_food_pack THEN 5::numeric END, c.gst_rate, c.gst_percentage) IS NULL
  ) THEN
    RAISE EXCEPTION 'HAMPER_COMPONENT_GST_UNKNOWN' USING ERRCODE = '22023';
  END IF;

  RETURN QUERY
  WITH comp AS (
    SELECT
      coalesce(
        b.tax_gst_rate_override,
        CASE WHEN b.is_primary_food_pack THEN 5::numeric END,
        c.gst_rate, c.gst_percentage
      ) AS rate,
      coalesce(nullif(btrim(b.tax_hsn_override), ''), c.hsn_code) AS hsn
    FROM public.product_bom b
    JOIN public.products c ON c.id = b.component_product_id
    WHERE b.product_id = p_hamper_product_id
  )
  SELECT v_mode, g.rate, g.hsn, g.n::integer, NULL::text
  FROM (SELECT rate, hsn, count(*) AS n FROM comp GROUP BY rate, hsn) g
  WHERE v_mode = 'itemized_by_gst'
  UNION ALL
  SELECT v_mode, (SELECT max(rate) FROM comp), NULL::text, (SELECT count(*)::integer FROM comp),
         'COMBINED_SINGLE_LINE_APPLIES_HIGHEST_GST'
  WHERE v_mode = 'combined_single_line'
  ORDER BY 2 NULLS LAST, 3 NULLS LAST;
END;
$$;
REVOKE ALL ON FUNCTION public.hamper_billing_summary_v1(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.hamper_billing_summary_v1(uuid) TO authenticated, service_role;
