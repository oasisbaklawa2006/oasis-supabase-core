-- P0-01: commercial units, RGS primary packs and manufacturing kg.
-- No historical rows are rewritten. New governed B2B reservations snapshot the conversion.
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

CREATE OR REPLACE FUNCTION "public"."resolve_order_qty_to_kg"("_product_id" "uuid", "_qty" numeric, "_input_uom" "text") RETURNS TABLE("qty_in_kg" numeric, "qty_in_pcs" numeric, "b2b_price_total" numeric, "input_was" "text", "converted_to" "text", "confidence" "text")
    LANGUAGE "plpgsql" STABLE SET search_path = pg_catalog, public, auth
    AS $$

DECLARE
  p record;
  u text := lower(btrim(_input_uom));
  kg numeric;
  pcs numeric;
  grams numeric;
  conf text := 'HIGH';
BEGIN
  IF _qty IS NULL OR _qty < 0 THEN
    RETURN QUERY SELECT NULL::numeric,NULL::numeric,NULL::numeric,_input_uom,'kg'::text,'INVALID_QUANTITY'::text;
    RETURN;
  END IF;
  SELECT grams_per_piece, weight_per_pc_grams, pcs_per_kg, kg_per_primary_pack,
    kg_per_master_carton, packs_per_master_carton, price_per_kg, price_b2b
    INTO p FROM public.products WHERE id=_product_id AND is_active IS TRUE;
  IF NOT FOUND THEN
    RETURN QUERY SELECT NULL::numeric,NULL::numeric,NULL::numeric,_input_uom,'kg'::text,'PRODUCT_NOT_FOUND'::text;
    RETURN;
  END IF;
  grams := coalesce(CASE WHEN p.grams_per_piece > 0 THEN p.grams_per_piece END,
                    CASE WHEN p.weight_per_pc_grams > 0 THEN p.weight_per_pc_grams END,
                    CASE WHEN p.pcs_per_kg > 0 THEN 1000 / p.pcs_per_kg END);
  CASE
    WHEN u IN ('kg','kgs','kilo','kilos','kilogram','kilograms') THEN kg := _qty;
    WHEN u IN ('g','gm','gms','gram','grams') THEN kg := _qty / 1000;
    WHEN u IN ('pc','pcs','piece','pieces','piec','piecs','nos','no','unit','units','qty')
      THEN kg := _qty * grams / 1000;
    WHEN u IN ('box','boxes','pack','packs','packet','packets','tray','trays','jar','jars','tin','tins')
      THEN IF p.kg_per_primary_pack > 0 THEN kg := _qty * p.kg_per_primary_pack; END IF;
    WHEN u IN ('carton','cartons','master_carton','master carton','mc','ctn','ctns','case','cases')
      THEN
        IF p.kg_per_master_carton > 0 THEN kg := _qty * p.kg_per_master_carton;
        ELSIF p.kg_per_primary_pack > 0 AND p.packs_per_master_carton > 0
          THEN kg := _qty * p.kg_per_primary_pack * p.packs_per_master_carton;
        END IF;
    ELSE conf := 'LOW';
  END CASE;
  IF kg IS NULL THEN conf := 'LOW'; END IF;
  IF grams > 0 AND kg IS NOT NULL THEN pcs := round(kg * 1000 / grams, 0); END IF;
  RETURN QUERY SELECT kg, pcs, round(kg * coalesce(p.price_per_kg,p.price_b2b,0),0),
    _input_uom, 'kg'::text, conf;
END;
$$;

REVOKE ALL ON FUNCTION public.resolve_order_qty_to_kg(uuid,numeric,text) FROM PUBLIC, anon, authenticated, service_role;
-- Existing live ACL includes PUBLIC for this SECURITY INVOKER read-only helper.
GRANT EXECUTE ON FUNCTION public.resolve_order_qty_to_kg(uuid,numeric,text) TO PUBLIC, anon, authenticated, service_role;

ALTER TABLE public.inventory_reservations ADD COLUMN IF NOT EXISTS order_conversion_v1 jsonb;

CREATE OR REPLACE FUNCTION public.resolve_order_pack_conversion_v1(p_product_id uuid, p_quantity numeric, p_uom text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_pack numeric;
  v_kg numeric;
  v_conf text;
  v_count numeric;
  v_base jsonb := jsonb_build_object('commercial_quantity',p_quantity,'commercial_uom',p_uom);
BEGIN
  SELECT kg_per_primary_pack INTO v_pack FROM public.products WHERE id=p_product_id AND is_active IS TRUE;
  IF v_pack IS NULL OR v_pack <= 0 THEN
    RETURN v_base || jsonb_build_object('conversion_status','MISSING_PACK_WEIGHT','primary_pack_net_weight_kg',NULL,
      'primary_pack_count',NULL,'manufacturing_quantity_kg',NULL,'rounding_variance_kg',NULL);
  END IF;
  SELECT qty_in_kg, confidence INTO v_kg,v_conf FROM public.resolve_order_qty_to_kg(p_product_id,p_quantity,p_uom);
  IF p_quantity IS NULL OR p_quantity <= 0 OR v_kg IS NULL OR v_kg <= 0 OR v_conf <> 'HIGH' THEN
    RETURN v_base || jsonb_build_object('conversion_status','INCOMPLETE_COMMERCIAL_UOM','primary_pack_net_weight_kg',v_pack,
      'primary_pack_count',NULL,'manufacturing_quantity_kg',NULL,'rounding_variance_kg',NULL);
  END IF;
  v_count := ceil(v_kg / v_pack);
  RETURN v_base || jsonb_build_object('conversion_status','CONFIRMED','primary_pack_net_weight_kg',v_pack,
    'primary_pack_count',v_count,'manufacturing_quantity_kg',v_count*v_pack,
    'rounding_variance_kg',v_count*v_pack-v_kg);
END;
$$;
REVOKE ALL ON FUNCTION public.resolve_order_pack_conversion_v1(uuid,numeric,text) FROM PUBLIC, anon, authenticated, service_role;

-- Staff-only preview uses the original line's frozen commercial UOM.
CREATE OR REPLACE FUNCTION public.preview_rgs_order_conversion_v1(p_order_item_id uuid, p_quantity numeric)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE v_actor uuid := auth.uid(); v_line public.order_items%ROWTYPE;
BEGIN
  IF v_actor IS NULL OR NOT coalesce(public.is_inventory_manage_role((SELECT role FROM public.users WHERE id=v_actor AND is_active IS TRUE))
    OR public.is_inventory_receive_role((SELECT role FROM public.users WHERE id=v_actor AND is_active IS TRUE)),false) THEN
    RAISE EXCEPTION 'Not authorised to preview RGS conversion' USING ERRCODE='42501';
  END IF;
  PERFORM public.assert_inventory_store_mutation_access(v_actor,'FINISHED_GOODS');
  SELECT * INTO v_line FROM public.order_items WHERE id=p_order_item_id;
  IF NOT FOUND OR p_quantity IS NULL OR p_quantity <= 0 OR p_quantity > v_line.quantity THEN
    RAISE EXCEPTION 'FACTORY_ORDER_LINE_BINDING_MISMATCH' USING ERRCODE='23514';
  END IF;
  RETURN public.resolve_order_pack_conversion_v1(v_line.product_id,p_quantity,v_line.pack_size);
END;
$$;
REVOKE ALL ON FUNCTION public.preview_rgs_order_conversion_v1(uuid,numeric) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.preview_rgs_order_conversion_v1(uuid,numeric) TO authenticated;

CREATE OR REPLACE FUNCTION public.reserve_rgs_stock(
  p_reservation_number text, p_order_id uuid, p_product_id uuid, p_sku text, p_requested_qty numeric,
  p_source_department text, p_correlation_id text, p_priority text DEFAULT 'normal',
  p_location_code text DEFAULT 'FINISHED_GOODS', p_queue_item_id uuid DEFAULT NULL, p_customer_id uuid DEFAULT NULL,
  p_demand_source_type text DEFAULT 'b2b', p_demand_reference text DEFAULT NULL
)
RETURNS public.inventory_reservations LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_actor_id uuid := auth.uid(); v_existing public.inventory_reservations%ROWTYPE; v_balance record; v_reserve_qty numeric; v_status text;
  v_conversion jsonb; v_line public.order_items%ROWTYPE; v_requested numeric := p_requested_qty;
BEGIN
  IF v_actor_id IS NULL OR NOT public.is_inventory_manage_role((SELECT role FROM public.users WHERE id = v_actor_id AND is_active IS TRUE))
     AND NOT public.is_inventory_receive_role((SELECT role FROM public.users WHERE id = v_actor_id AND is_active IS TRUE)) THEN
    RAISE EXCEPTION 'Not authorised to reserve RGS stock' USING ERRCODE = '42501';
  END IF;
  PERFORM public.assert_inventory_store_mutation_access(v_actor_id, p_location_code);
  IF p_requested_qty IS NULL OR p_requested_qty <= 0 THEN RAISE EXCEPTION 'Requested quantity must be positive'; END IF;
  IF nullif(btrim(p_correlation_id), '') IS NULL THEN RAISE EXCEPTION 'A correlation id is required'; END IF;
  IF p_demand_source_type NOT IN ('b2b', 'pna', 'outlet', 'internal') THEN RAISE EXCEPTION 'Unknown demand source type %', p_demand_source_type; END IF;
  IF p_demand_source_type = 'b2b' AND p_order_id IS NULL THEN RAISE EXCEPTION 'order_id is required for a b2b demand source'; END IF;
  IF p_demand_source_type <> 'b2b' AND p_order_id IS NOT NULL THEN RAISE EXCEPTION 'order_id must be null for a non-b2b demand source'; END IF;
  SELECT * INTO v_existing FROM public.inventory_reservations WHERE correlation_id = p_correlation_id;
  IF FOUND THEN
    IF v_existing.reserved_by IS DISTINCT FROM v_actor_id
       OR v_existing.order_id IS DISTINCT FROM p_order_id
       OR v_existing.product_id IS DISTINCT FROM p_product_id
       OR v_existing.sku IS DISTINCT FROM p_sku
       OR v_existing.location_code IS DISTINCT FROM p_location_code
       OR coalesce((v_existing.order_conversion_v1->>'commercial_quantity')::numeric,v_existing.requested_qty) IS DISTINCT FROM p_requested_qty
       OR v_existing.demand_source_type IS DISTINCT FROM p_demand_source_type
       OR v_existing.demand_reference IS DISTINCT FROM p_demand_reference THEN
      RAISE EXCEPTION 'RESERVATION_CORRELATION_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN v_existing;
  END IF;
  -- Only typed B2B order lines use the new pack contract. Other demand
  -- sources retain their existing quantity semantics.
  IF p_demand_source_type='b2b' AND p_demand_reference LIKE 'order_item:%' THEN
    SELECT * INTO v_line FROM public.order_items WHERE id=substring(p_demand_reference from 12)::uuid;
    IF NOT FOUND OR v_line.order_id IS DISTINCT FROM p_order_id OR v_line.product_id IS DISTINCT FROM p_product_id
       OR p_requested_qty > v_line.quantity THEN
      RAISE EXCEPTION 'FACTORY_ORDER_LINE_BINDING_MISMATCH' USING ERRCODE='23514';
    END IF;
    v_conversion := public.resolve_order_pack_conversion_v1(p_product_id,p_requested_qty,v_line.pack_size);
    IF v_conversion->>'conversion_status' <> 'CONFIRMED' THEN
      IF EXISTS (SELECT 1 FROM public.orders WHERE id=p_order_id AND order_origin='LEGACY_ERP') THEN
        -- Historical ERP rows retain their prior units with an explicit warning.
        v_conversion := v_conversion || jsonb_build_object('conversion_status','LEGACY_UNCONFIGURED');
      ELSE
        RAISE EXCEPTION 'SKU_CONVERSION_INCOMPLETE: configure primary pack weight and commercial UOM for SKU %',p_sku USING ERRCODE='22023';
      END IF;
    ELSE
      v_requested := (v_conversion->>'primary_pack_count')::numeric;
    END IF;
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_product_id::text || ':' || p_sku || ':' || p_location_code, 0));
  SELECT * INTO v_balance FROM public.inventory_stock_balances WHERE product_id = p_product_id AND sku = p_sku AND location_code = p_location_code FOR UPDATE;
  v_reserve_qty := least(v_requested, CASE WHEN v_conversion->>'conversion_status'='CONFIRMED'
    THEN floor(coalesce(v_balance.available_qty,0)) ELSE coalesce(v_balance.available_qty,0) END);
  IF v_reserve_qty > 0 THEN
    IF FOUND THEN UPDATE public.inventory_stock_balances SET available_qty = available_qty - v_reserve_qty, reserved_qty = reserved_qty + v_reserve_qty, version = version + 1, updated_at = now()
      WHERE product_id = p_product_id AND sku = p_sku AND location_code = p_location_code;
    ELSE RAISE EXCEPTION 'Stock balance disappeared during reservation' USING ERRCODE = '40001'; END IF;
  END IF;
  v_status := CASE WHEN v_reserve_qty >= v_requested THEN 'reserved' WHEN v_reserve_qty > 0 THEN 'partially_reserved' ELSE 'pending' END;
  INSERT INTO public.inventory_reservations (reservation_number, order_id, queue_item_id, customer_id, product_id, sku, requested_qty, reserved_qty, reservation_status, reservation_priority, source_department, location_code, reserved_by, correlation_id, demand_source_type, demand_reference, order_conversion_v1)
    VALUES (p_reservation_number, p_order_id, p_queue_item_id, p_customer_id, p_product_id, p_sku, v_requested, v_reserve_qty, v_status, coalesce(p_priority, 'normal'), p_source_department, p_location_code, v_actor_id, p_correlation_id, p_demand_source_type, p_demand_reference, v_conversion)
    RETURNING * INTO v_existing;
  IF v_reserve_qty > 0 THEN INSERT INTO public.inventory_movements (movement_type, reservation_id, product_id, sku, quantity, source_location, actor_id, correlation_id, metadata)
    VALUES ('reservation_created', v_existing.id, p_product_id, p_sku, v_reserve_qty, p_location_code, v_actor_id, p_correlation_id, jsonb_build_object('requested_qty', p_requested_qty, 'demand_source_type', p_demand_source_type)); END IF;
  RETURN v_existing;
END;
$$;


CREATE OR REPLACE FUNCTION public.enforce_rgs_factory_line_reference_v1()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_line public.order_items%ROWTYPE;
  v_order public.orders%ROWTYPE;
  v_line_id uuid;
  v_conversion jsonb;
BEGIN
  IF NEW.demand_source_type <> 'b2b' THEN
    IF NEW.order_item_id IS NOT NULL THEN
      RAISE EXCEPTION 'FACTORY_ORDER_LINE_SOURCE_MUST_BE_B2B' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
  END IF;
  SELECT * INTO v_order FROM public.orders WHERE id=NEW.order_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'FACTORY_ORDER_NOT_FOUND' USING ERRCODE='23503';
  END IF;
  IF NEW.demand_reference IS NULL OR NEW.demand_reference NOT LIKE 'order_item:%' THEN
    -- Legacy ERP reservations with missing line data remain readable. For
    -- new governed in-production orders, never accept an unanchored RGS
    -- reservation; routing without an original line is forbidden.
    IF v_order.order_origin <> 'LEGACY_ERP'
      AND v_order.status IN ('manufacturing','in_production','partial_ready')
    THEN
      RAISE EXCEPTION 'FACTORY_ORDER_LINE_REFERENCE_REQUIRED' USING ERRCODE='23514';
    END IF;
    IF NEW.order_item_id IS NOT NULL THEN
      RAISE EXCEPTION 'FACTORY_LINE_REFERENCE_AND_ID_MUST_AGREE' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
  END IF;

  v_line_id := substring(NEW.demand_reference from length('order_item:') + 1)::uuid;
  SELECT * INTO v_line FROM public.order_items WHERE id = v_line_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'FACTORY_ORDER_LINE_NOT_FOUND' USING ERRCODE='23503';
  END IF;
  v_conversion := public.resolve_order_pack_conversion_v1(v_line.product_id,v_line.quantity,v_line.pack_size);
  IF v_line.order_id IS DISTINCT FROM NEW.order_id
    OR v_line.product_id IS DISTINCT FROM NEW.product_id
    OR NEW.requested_qty <= 0
    OR (v_conversion->>'conversion_status'='CONFIRMED' AND
      (NEW.requested_qty <> floor(NEW.requested_qty) OR NEW.requested_qty > (v_conversion->>'primary_pack_count')::numeric))
    OR (v_conversion->>'conversion_status'<>'CONFIRMED' AND
      (v_order.order_origin IS DISTINCT FROM 'LEGACY_ERP' OR NEW.requested_qty > v_line.quantity))
  THEN
    RAISE EXCEPTION 'FACTORY_ORDER_LINE_BINDING_MISMATCH' USING ERRCODE='23514';
  END IF;
  IF v_order.order_origin IS DISTINCT FROM 'LEGACY_ERP'
    AND NEW.order_conversion_v1->>'conversion_status' IS DISTINCT FROM 'CONFIRMED' THEN
    RAISE EXCEPTION 'SKU_CONVERSION_INCOMPLETE: configure primary pack weight and commercial UOM' USING ERRCODE='22023';
  END IF;
  IF NEW.order_conversion_v1->>'conversion_status'='CONFIRMED' THEN
    v_conversion := public.resolve_order_pack_conversion_v1(v_line.product_id,
      (NEW.order_conversion_v1->>'commercial_quantity')::numeric,v_line.pack_size);
    IF v_conversion IS DISTINCT FROM NEW.order_conversion_v1
      OR (v_conversion->>'commercial_quantity')::numeric > v_line.quantity
      OR NEW.requested_qty <> (v_conversion->>'primary_pack_count')::numeric
    THEN RAISE EXCEPTION 'FACTORY_ORDER_LINE_BINDING_MISMATCH' USING ERRCODE='23514'; END IF;
  END IF;
  IF NEW.order_item_id IS NOT NULL AND NEW.order_item_id <> v_line_id THEN
    RAISE EXCEPTION 'FACTORY_ORDER_LINE_ID_MISMATCH' USING ERRCODE='23514';
  END IF;

  IF v_order.order_origin <> 'LEGACY_ERP' THEN
    IF v_order.status NOT IN ('manufacturing','in_production','partial_ready') THEN
      RAISE EXCEPTION 'FINANCE_RELEASE_REQUIRED_BEFORE_FACTORY_RESERVATION' USING ERRCODE='55000';
    END IF;
    -- Status alone is not a Finance clearance; verify the current version/PI.
    PERFORM public.assert_active_operations_clearance_v1(v_order.id);
  END IF;
  NEW.order_item_id := v_line_id;
  RETURN NEW;
END;
$function$;


DROP TRIGGER IF EXISTS trg_factory_rgs_line_reference ON public.inventory_reservations;
CREATE TRIGGER trg_factory_rgs_line_reference
 BEFORE INSERT OR UPDATE OF order_id, product_id, sku, requested_qty, demand_source_type,
   demand_reference, order_item_id, order_conversion_v1
 ON public.inventory_reservations FOR EACH ROW
 EXECUTE FUNCTION public.enforce_rgs_factory_line_reference_v1();

CREATE OR REPLACE FUNCTION public.create_production_shortage_demand(
  p_reservation_id uuid, p_department text, p_priority text, p_correlation_id text
) RETURNS public.production_jobs
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor_id uuid := auth.uid();
  v_reservation public.inventory_reservations%ROWTYPE;
  v_canonical_department text;
  v_shortage numeric;
  v_job public.production_jobs%ROWTYPE;
BEGIN
  IF v_actor_id IS NULL OR NOT public.is_inventory_manage_role(
    (SELECT role FROM public.users WHERE id = v_actor_id AND is_active IS TRUE)
  ) THEN
    RAISE EXCEPTION 'Not authorised to create production shortage demand' USING ERRCODE = '42501';
  END IF;
  IF nullif(btrim(p_correlation_id), '') IS NULL THEN
    RAISE EXCEPTION 'A correlation id is required';
  END IF;

  v_canonical_department := public.canonical_production_department(p_department);
  IF v_canonical_department IS NULL THEN
    RAISE EXCEPTION 'Unknown production department %', p_department;
  END IF;

  SELECT * INTO v_reservation
  FROM public.inventory_reservations WHERE id = p_reservation_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Reservation not found'; END IF;
  IF v_reservation.reservation_status NOT IN ('pending', 'partially_reserved', 'reserved') THEN
    RAISE EXCEPTION 'Reservation % is not eligible for production-shortage routing', p_reservation_id;
  END IF;

  -- A previous partial release reduces reserved_qty already. released_qty is
  -- history, not an additional current cover for this demand.
  v_shortage := v_reservation.requested_qty - v_reservation.reserved_qty
                - v_reservation.fulfilled_qty;
  IF v_reservation.order_conversion_v1->>'conversion_status'='CONFIRMED' THEN
    v_shortage := v_shortage * (v_reservation.order_conversion_v1->>'primary_pack_net_weight_kg')::numeric;
  END IF;
  IF v_shortage <= 0 THEN
    RAISE EXCEPTION 'Reservation % has no shortage to route to production', p_reservation_id;
  END IF;

  -- Keep the existing one-open-job-per-reservation+department authority.
  SELECT * INTO v_job
  FROM public.production_jobs
  WHERE reservation_id = p_reservation_id
    AND canonical_department = v_canonical_department
    AND status NOT IN ('rejected', 'completed', 'transferred');
  IF FOUND THEN RETURN v_job; END IF;

  INSERT INTO public.production_jobs (
    order_id, product_id, department, reservation_id, requested_by, assigned_qty,
    priority, status, stage, correlation_id
  ) VALUES (
    v_reservation.order_id, v_reservation.product_id, v_canonical_department,
    p_reservation_id, v_actor_id, v_shortage, coalesce(p_priority, 'normal'),
    'pending', 'prep', p_correlation_id
  ) RETURNING * INTO v_job;
  RETURN v_job;
END;
$function$;


CREATE OR REPLACE FUNCTION public.dispatch_production_to_rgs(
  p_job_id uuid,
  p_dispatched_qty numeric,
  p_correlation_id text,
  p_destination_store_code text DEFAULT 'FINISHED_GOODS'
)
RETURNS public.production_rgs_transfers
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_job public.production_jobs%ROWTYPE;
  v_transfer public.production_rgs_transfers%ROWTYPE;
  v_product_sku text;
  v_pack numeric;
  v_transfer_qty numeric := p_dispatched_qty;
  v_declared_qty numeric;
BEGIN
  IF v_actor_id IS NULL OR NOT public.is_internal_staff(v_actor_id) THEN
    RAISE EXCEPTION 'Not authorised' USING ERRCODE = '42501';
  END IF;
  IF nullif(btrim(p_correlation_id), '') IS NULL THEN
    RAISE EXCEPTION 'A correlation id is required';
  END IF;

  SELECT * INTO v_transfer FROM public.production_rgs_transfers WHERE correlation_id = p_correlation_id;
  IF FOUND THEN RETURN v_transfer; END IF;

  SELECT * INTO v_job FROM public.production_jobs WHERE id = p_job_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Production job not found'; END IF;
  IF v_job.status <> 'completed' OR NOT v_job.locked THEN
    RAISE EXCEPTION 'Job must be declared ready before dispatch to RGS';
  END IF;
  IF p_dispatched_qty IS NULL OR p_dispatched_qty <= 0 OR p_dispatched_qty > v_job.produced_qty THEN
    RAISE EXCEPTION 'Dispatched quantity must be positive and cannot exceed declared output';
  END IF;

  -- Governed B2B jobs are measured in kg. RGS custody is in whole
  -- primary packs. Keep legacy jobs in their existing units.
  SELECT (r.order_conversion_v1->>'primary_pack_net_weight_kg')::numeric
    INTO v_pack FROM public.inventory_reservations r
    WHERE r.id=v_job.reservation_id AND r.order_conversion_v1->>'conversion_status'='CONFIRMED';
  v_declared_qty := v_job.produced_qty;
  IF v_pack > 0 THEN
    IF mod(p_dispatched_qty,v_pack) <> 0 THEN
      RAISE EXCEPTION 'PRODUCTION_DISPATCH_REQUIRES_WHOLE_PACKS' USING ERRCODE='22023';
    END IF;
    v_transfer_qty := p_dispatched_qty / v_pack;
    v_declared_qty := floor(v_job.produced_qty / v_pack);
  END IF;

  SELECT sku INTO v_product_sku FROM public.products WHERE id = v_job.product_id;

  INSERT INTO public.production_rgs_transfers (
    job_id, product_id, sku, quantity, declared_qty, batch_number, transferred_by,
    status, destination_store_code, correlation_id
  ) VALUES (
    p_job_id, v_job.product_id, v_product_sku, v_transfer_qty, v_declared_qty, v_job.batch_number, v_actor_id,
    'in_transit', p_destination_store_code, p_correlation_id
  )
  RETURNING * INTO v_transfer;

  UPDATE public.production_jobs SET status = 'transferred', updated_at = now() WHERE id = p_job_id;

  RETURN v_transfer;
END;
$$;


REVOKE ALL ON FUNCTION public.dispatch_production_to_rgs(uuid,numeric,text,text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.dispatch_production_to_rgs(uuid,numeric,text,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.buyer_product_prices_v1()
RETURNS TABLE(
  product_id uuid,
  selling_price numeric,
  currency text,
  uom text,
  gst_rate numeric,
  tax_inclusive boolean,
  applied_discount_percent numeric,
  minimum_order_quantity numeric,
  minimum_order_uom text,
  order_increment numeric,
  order_increment_uom text,
  valid_from date,
  valid_until date
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  WITH buyer AS (
    SELECT
      c.id AS company_id,
      0::numeric AS discount_percent
    FROM public.companies c
    WHERE c.id = public.customer_buyer_eligible_company_id()
  ), ranked_prices AS (
    SELECT
      r.product_id,
      coalesce(r.calculated_price, r.base_price)::numeric AS listed_price,
      r.currency,
      r.uom,
      r.gst_rate,
      coalesce(r.tax_inclusive, false) AS tax_inclusive,
      r.valid_from,
      r.valid_until,
      row_number() OVER (
        PARTITION BY r.product_id
        ORDER BY r.valid_from DESC NULLS LAST,
                 r.approved_at DESC NULLS LAST,
                 r.updated_at DESC NULLS LAST,
                 r.id DESC
      ) AS rn
    FROM public.product_pricing_rules r
    JOIN public.published_products_v1() pp ON pp.product_id = r.product_id
    WHERE lower(coalesce(r.price_channel, '')) = 'b2b'
      AND lower(coalesce(r.approval_status, '')) = 'approved'
      AND coalesce(r.calculated_price, r.base_price) > 0
      AND (r.valid_from IS NULL OR r.valid_from <= (statement_timestamp() AT TIME ZONE 'Asia/Kolkata')::date)
      AND (r.valid_until IS NULL OR r.valid_until >= (statement_timestamp() AT TIME ZONE 'Asia/Kolkata')::date)
  ), b2b_moq AS (
    SELECT
      m.product_id,
      coalesce(m.moq_applicable, true) AS moq_applicable,
      CASE WHEN coalesce(m.moq_applicable, true) THEN m.moq_value::numeric END AS moq_value,
      CASE WHEN coalesce(m.moq_applicable, true) THEN nullif(btrim(m.moq_uom), '') END AS moq_uom,
      CASE WHEN coalesce(m.moq_applicable, true) THEN m.increment_value::numeric END AS increment_value,
      CASE WHEN coalesce(m.moq_applicable, true) THEN nullif(btrim(m.increment_uom), '') END AS increment_uom,
      row_number() OVER (
        PARTITION BY m.product_id
        ORDER BY m.updated_at DESC NULLS LAST, m.created_at DESC NULLS LAST, m.id DESC
      ) AS rn
    FROM public.product_moq_rules m
    WHERE lower(coalesce(m.channel, '')) = 'b2b'
  )
  SELECT
    rp.product_id,
    round(rp.listed_price * (1 - b.discount_percent / 100), 2) AS selling_price,
    coalesce(nullif(btrim(rp.currency), ''), 'INR') AS currency,
    rp.uom,
    rp.gst_rate,
    rp.tax_inclusive,
    b.discount_percent AS applied_discount_percent,
    CASE WHEN bm.product_id IS NOT NULL AND NOT coalesce(bm.moq_applicable, true) THEN NULL ELSE coalesce(bm.moq_value, p.moq_value::numeric, p.moq_packs::numeric, p.moq::numeric) END AS minimum_order_quantity,
    CASE WHEN bm.product_id IS NOT NULL AND NOT coalesce(bm.moq_applicable, true) THEN NULL ELSE coalesce(
      bm.moq_uom,
      nullif(btrim(p.moq_uom), ''),
      CASE WHEN p.moq_packs IS NOT NULL THEN 'pack' END,
      nullif(btrim(p.b2b_uom), ''),
      nullif(btrim(rp.uom), '')
    ) END AS minimum_order_uom,
    CASE WHEN bm.product_id IS NOT NULL AND NOT coalesce(bm.moq_applicable, true) THEN NULL ELSE coalesce(bm.increment_value, p.increment_value::numeric, 1::numeric) END AS order_increment,
    CASE WHEN bm.product_id IS NOT NULL AND NOT coalesce(bm.moq_applicable, true) THEN NULL ELSE coalesce(
      bm.increment_uom,
      nullif(btrim(p.increment_uom), ''),
      nullif(btrim(p.moq_uom), ''),
      nullif(btrim(p.b2b_uom), ''),
      nullif(btrim(rp.uom), '')
    ) END AS order_increment_uom,
    rp.valid_from,
    rp.valid_until
  FROM ranked_prices rp
  CROSS JOIN buyer b
  JOIN public.products p ON p.id = rp.product_id
  LEFT JOIN b2b_moq bm ON bm.product_id = rp.product_id AND bm.rn = 1
  WHERE rp.rn = 1
  ORDER BY rp.product_id;
$$;


create or replace function public.customer_resolve_buyer_product_authority_v1(
  p_company_id uuid,
  p_product_id uuid
)
returns table (
  product_id uuid,
  selling_price numeric,
  currency text,
  uom text,
  gst_rate numeric,
  tax_inclusive boolean,
  minimum_order_quantity numeric,
  minimum_order_uom text,
  order_increment numeric,
  order_increment_uom text,
  min_carton_qty numeric,
  sku text,
  product_name text,
  is_available boolean
)
language sql
stable
security definer
set search_path to pg_catalog, public
as $$
  with company_ctx as (
    select
      c.id as company_id,
      0::numeric as discount_percent
    from public.companies c
    where c.id = p_company_id
      and lower(coalesce(c.status, '')) in ('active', 'approved')
      and coalesce(c.is_frozen, false) is false
  ), ranked_prices as (
    select
      r.product_id,
      coalesce(r.calculated_price, r.base_price)::numeric as listed_price,
      r.currency,
      r.uom,
      r.gst_rate,
      coalesce(r.tax_inclusive, false) as tax_inclusive,
      row_number() over (
        order by r.valid_from desc nulls last,
                 r.approved_at desc nulls last,
                 r.updated_at desc nulls last,
                 r.id desc
      ) as rn
    from public.product_pricing_rules r
    join public.published_products_v1() pp on pp.product_id = r.product_id
    where r.product_id = p_product_id
      and lower(coalesce(r.price_channel, '')) = 'b2b'
      and lower(coalesce(r.approval_status, '')) = 'approved'
      and coalesce(r.calculated_price, r.base_price) > 0
      and (r.valid_from is null or r.valid_from <= (statement_timestamp() AT TIME ZONE 'Asia/Kolkata')::date)
      and (r.valid_until is null or r.valid_until >= (statement_timestamp() AT TIME ZONE 'Asia/Kolkata')::date)
  ), b2b_moq as (
    select
      m.product_id,
      coalesce(m.moq_applicable, true) as moq_applicable,
      case when coalesce(m.moq_applicable, true) then m.moq_value::numeric end as moq_value,
      case when coalesce(m.moq_applicable, true) then nullif(btrim(m.moq_uom), '') end as moq_uom,
      case when coalesce(m.moq_applicable, true) then m.increment_value::numeric end as increment_value,
      case when coalesce(m.moq_applicable, true) then nullif(btrim(m.increment_uom), '') end as increment_uom,
      m.min_carton_qty::numeric as min_carton_qty
    from public.product_moq_rules m
    where m.product_id = p_product_id
      and lower(coalesce(m.channel, '')) = 'b2b'
    order by m.updated_at desc nulls last, m.created_at desc nulls last, m.id desc
    limit 1
  )
  select
    p.id as product_id,
    round(rp.listed_price * (1 - cc.discount_percent / 100), 2) as selling_price,
    coalesce(nullif(btrim(rp.currency), ''), 'INR') as currency,
    rp.uom,
    rp.gst_rate,
    rp.tax_inclusive,
    case
      when bm.product_id is not null and not coalesce(bm.moq_applicable, true) then null
      else coalesce(bm.moq_value, p.moq_value::numeric, p.moq_packs::numeric, p.moq::numeric)
    end as minimum_order_quantity,
    case
      when bm.product_id is not null and not coalesce(bm.moq_applicable, true) then null
      else coalesce(
        bm.moq_uom,
        nullif(btrim(p.moq_uom), ''),
        case when p.moq_packs is not null then 'pack' end,
        nullif(btrim(p.b2b_uom), ''),
        nullif(btrim(rp.uom), '')
      )
    end as minimum_order_uom,
    case
      when bm.product_id is not null and not coalesce(bm.moq_applicable, true) then null
      else coalesce(bm.increment_value, p.increment_value::numeric, 1::numeric)
    end as order_increment,
    case
      when bm.product_id is not null and not coalesce(bm.moq_applicable, true) then null
      else coalesce(
        bm.increment_uom,
        nullif(btrim(p.increment_uom), ''),
        nullif(btrim(p.moq_uom), ''),
        nullif(btrim(p.b2b_uom), ''),
        nullif(btrim(rp.uom), '')
      )
    end as order_increment_uom,
    bm.min_carton_qty,
    nullif(btrim(p.sku), '') as sku,
    coalesce(nullif(btrim(p.product_name), ''), nullif(btrim(p.name), ''), 'Product') as product_name,
    (rp.product_id is not null) as is_available
  from public.products p
  cross join company_ctx cc
  left join ranked_prices rp on rp.product_id = p.id and rp.rn = 1
  left join b2b_moq bm on bm.product_id = p.id
  where p.id = p_product_id
    and cc.company_id is not null;
$$;


REVOKE ALL ON FUNCTION public.enforce_rgs_factory_line_reference_v1() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.reserve_rgs_stock(text,uuid,uuid,text,numeric,text,text,text,text,uuid,uuid,text,text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.reserve_rgs_stock(text,uuid,uuid,text,numeric,text,text,text,text,uuid,uuid,text,text) TO authenticated;
REVOKE ALL ON FUNCTION public.create_production_shortage_demand(uuid,text,text,text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.create_production_shortage_demand(uuid,text,text,text) TO authenticated;
REVOKE ALL ON FUNCTION public.buyer_product_prices_v1() FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.buyer_product_prices_v1() TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.customer_resolve_buyer_product_authority_v1(uuid,uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.customer_resolve_buyer_product_authority_v1(uuid,uuid) TO service_role;

-- Day-end quantities are expressed in kg, including governed pack transfers.
CREATE OR REPLACE FUNCTION public.submit_production_day_end(
  p_department text,
  p_business_date date,
  p_exception_notes text DEFAULT NULL,
  p_corrects_signoff_id uuid DEFAULT NULL,
  p_correlation_id text DEFAULT NULL
)
RETURNS public.production_day_end_signoffs
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_actor_dept text;
  v_canonical_dept text;
  v_correlation_id text := nullif(btrim(coalesce(p_correlation_id, '')), '');
  v_existing public.production_day_end_signoffs%ROWTYPE;
  v_corrects public.production_day_end_signoffs%ROWTYPE;
  v_summary jsonb;
  v_signoff public.production_day_end_signoffs%ROWTYPE;
BEGIN
  IF v_actor_id IS NULL OR public.is_internal_staff(v_actor_id) IS NOT TRUE THEN
    RAISE EXCEPTION 'Not authorised to submit a production day-end signoff' USING ERRCODE = '42501';
  END IF;
  IF v_correlation_id IS NULL THEN
    RAISE EXCEPTION 'A correlation id is required';
  END IF;
  IF p_business_date IS NULL THEN
    RAISE EXCEPTION 'A business date is required';
  END IF;
  IF p_business_date > current_date THEN
    RAISE EXCEPTION 'Cannot sign off a future business date';
  END IF;

  v_canonical_dept := public.canonical_production_department(p_department);
  IF v_canonical_dept IS NULL THEN
    RAISE EXCEPTION 'Unknown production department %', p_department;
  END IF;

  SELECT upper(role) INTO v_actor_role FROM public.users WHERE id = v_actor_id;
  v_actor_dept := public.role_canonical_department(v_actor_role);
  IF v_actor_dept IS DISTINCT FROM v_canonical_dept
     AND v_actor_role NOT IN ('SUPER_ADMIN', 'ADMIN', 'OPERATIONS_MANAGER', 'PRODUCTION_MANAGER') THEN
    RAISE EXCEPTION 'Actor is not authorised to sign off department %', v_canonical_dept USING ERRCODE = '42501';
  END IF;

  -- Idempotent by correlation_id: a retried submission returns the same
  -- signed record rather than creating a second one -- but only if it's
  -- genuinely a retry of *this* department/date, not a correlation_id
  -- accidentally reused for a different signoff (which would otherwise
  -- silently report success against the wrong record).
  SELECT * INTO v_existing FROM public.production_day_end_signoffs WHERE correlation_id = v_correlation_id;
  IF FOUND THEN
    IF v_existing.department <> v_canonical_dept OR v_existing.business_date <> p_business_date THEN
      RAISE EXCEPTION 'correlation_id % is already in use by a different department or business date', v_correlation_id;
    END IF;
    RETURN v_existing;
  END IF;

  IF p_corrects_signoff_id IS NOT NULL THEN
    SELECT * INTO v_corrects FROM public.production_day_end_signoffs WHERE id = p_corrects_signoff_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Signoff to correct % not found', p_corrects_signoff_id;
    END IF;
    IF v_corrects.department <> v_canonical_dept OR v_corrects.business_date <> p_business_date THEN
      RAISE EXCEPTION 'A correction must reference a signoff for the same department and business date';
    END IF;
  END IF;

  -- Real, non-fabricated department-wise snapshot computed live from the
  -- existing governed schema -- never a duplicate of operational truth.
  -- "pj.canonical_department = v_canonical_dept" everywhere below uses the
  -- trigger-maintained, indexed column from the department-taxonomy
  -- migration (idx_production_jobs_canonical_department) rather than
  -- calling canonical_production_department(pj.department) per row.
  -- production_issues has no equivalent maintained column yet, so the
  -- escalations_open subquery below still calls the function directly
  -- against an index built for that call shape.
  SELECT jsonb_build_object(
    'department', v_canonical_dept,
    'business_date', p_business_date,
    'opening_pending_jobs', (
      SELECT count(*) FROM public.production_jobs pj
      WHERE pj.canonical_department = v_canonical_dept
        AND pj.status = 'pending'
    ),
    'jobs_received_today', (
      SELECT count(*) FROM public.production_jobs pj
      WHERE pj.canonical_department = v_canonical_dept
        AND pj.created_at >= p_business_date AND pj.created_at < p_business_date + interval '1 day'
    ),
    'quantity_required_today', (
      SELECT coalesce(sum(pj.assigned_qty), 0) FROM public.production_jobs pj
      WHERE pj.canonical_department = v_canonical_dept
        AND pj.created_at >= p_business_date AND pj.created_at < p_business_date + interval '1 day'
    ),
    'quantity_produced_today', (
      SELECT coalesce(sum(pjo.produced_qty), 0)
      FROM public.production_job_outputs pjo
      JOIN public.production_jobs pj ON pj.id = pjo.job_id
      WHERE pj.canonical_department = v_canonical_dept
        AND pjo.created_at >= p_business_date AND pjo.created_at < p_business_date + interval '1 day'
    ),
    'wastage_today', (
      SELECT coalesce(sum(pjo.wasted_qty), 0)
      FROM public.production_job_outputs pjo
      JOIN public.production_jobs pj ON pj.id = pjo.job_id
      WHERE pj.canonical_department = v_canonical_dept
        AND pjo.created_at >= p_business_date AND pjo.created_at < p_business_date + interval '1 day'
    ),
    'batches_recorded_today', (
      SELECT coalesce(jsonb_agg(DISTINCT pjo.batch_number), '[]'::jsonb)
      FROM public.production_job_outputs pjo
      JOIN public.production_jobs pj ON pj.id = pjo.job_id
      WHERE pj.canonical_department = v_canonical_dept
        AND pjo.created_at >= p_business_date AND pjo.created_at < p_business_date + interval '1 day'
        AND pjo.batch_number IS NOT NULL
    ),
    'completed_jobs_today', (
      SELECT count(*) FROM public.production_jobs pj
      WHERE pj.canonical_department = v_canonical_dept
        AND pj.status = 'completed' AND pj.completed_at >= p_business_date AND pj.completed_at < p_business_date + interval '1 day'
    ),
    'goods_declared_ready_today', (
      SELECT count(*) FROM public.production_jobs pj
      WHERE pj.canonical_department = v_canonical_dept
        AND pj.status = 'completed' AND pj.stage = 'ready' AND pj.completed_at >= p_business_date AND pj.completed_at < p_business_date + interval '1 day'
    ),
    'shortfall_completed_jobs', (
      SELECT coalesce(jsonb_agg(jsonb_build_object(
        'job_id', pj.id, 'batch_number', pj.batch_number,
        'assigned_qty', pj.assigned_qty, 'produced_qty', pj.produced_qty
      )), '[]'::jsonb)
      FROM public.production_jobs pj
      WHERE pj.canonical_department = v_canonical_dept
        AND pj.status = 'completed' AND pj.completed_at >= p_business_date AND pj.completed_at < p_business_date + interval '1 day'
        AND coalesce(pj.produced_qty, 0) < pj.assigned_qty
    ),
    'wip_jobs', (
      SELECT coalesce(jsonb_agg(jsonb_build_object(
        'job_id', pj.id, 'status', pj.status, 'stage', pj.stage,
        'assigned_qty', pj.assigned_qty, 'produced_qty', coalesce(pj.produced_qty, 0),
        'balance_qty', pj.assigned_qty - coalesce(pj.produced_qty, 0)
      )), '[]'::jsonb)
      FROM public.production_jobs pj
      WHERE pj.canonical_department = v_canonical_dept
        AND pj.status IN ('accepted', 'in_production')
    ),
    'paused_jobs', (
      SELECT coalesce(jsonb_agg(jsonb_build_object(
        'job_id', pp.job_id, 'reason', pp.reason, 'comment', pp.comment, 'paused_at', pp.paused_at
      )), '[]'::jsonb)
      FROM public.production_pauses pp
      JOIN public.production_jobs pj ON pj.id = pp.job_id
      WHERE pj.canonical_department = v_canonical_dept
        AND pp.resumed_at IS NULL
    ),
    'material_under_department_custody', (
      SELECT coalesce(sum(pj.assigned_qty - coalesce(pj.produced_qty, 0)), 0)
      FROM public.production_jobs pj
      WHERE pj.canonical_department = v_canonical_dept
        AND pj.status NOT IN ('completed', 'transferred', 'rejected')
    ),
    'urgent_jobs_outstanding', (
      SELECT count(*) FROM public.production_jobs pj
      WHERE pj.canonical_department = v_canonical_dept
        AND pj.priority IN ('urgent', 'red')
        AND pj.status NOT IN ('completed', 'transferred', 'rejected')
    ),
    'goods_handed_to_rgs_today', (
      -- Governed transfers carry primary packs; historical transfers retain
      -- their previous kg convention. Use the reservation's frozen weight.
      SELECT coalesce(sum(CASE
        WHEN r.order_conversion_v1->>'conversion_status' = 'CONFIRMED'
          THEN prt.quantity * (r.order_conversion_v1->>'primary_pack_net_weight_kg')::numeric
        ELSE prt.quantity
      END), 0)
      FROM public.production_rgs_transfers prt
      JOIN public.production_jobs pj ON pj.id = prt.job_id
      LEFT JOIN public.inventory_reservations r ON r.id = pj.reservation_id
      WHERE pj.canonical_department = v_canonical_dept
        AND prt.created_at >= p_business_date AND prt.created_at < p_business_date + interval '1 day'
    ),
    'handovers_awaiting_rgs_acknowledgement', (
      SELECT coalesce(jsonb_agg(jsonb_build_object(
        'job_id', prt.job_id, 'status', prt.status, 'quantity', prt.quantity, 'created_at', prt.created_at
      )), '[]'::jsonb)
      FROM public.production_rgs_transfers prt
      JOIN public.production_jobs pj ON pj.id = prt.job_id
      WHERE pj.canonical_department = v_canonical_dept
        AND prt.status NOT IN ('accepted', 'rejected', 'cancelled')
    ),
    'escalations_open', (
      SELECT coalesce(jsonb_agg(jsonb_build_object(
        'issue_id', pi.id, 'job_id', pi.job_id, 'issue_type', pi.issue_type, 'comment', pi.comment, 'created_at', pi.created_at
      )), '[]'::jsonb)
      FROM public.production_issues pi
      WHERE public.canonical_production_department(pi.department) = v_canonical_dept
        AND pi.status = 'open'
    )
  ) INTO v_summary;

  BEGIN
    INSERT INTO public.production_day_end_signoffs (
      department, business_date, summary, exception_notes, signed_by, corrects_signoff_id, correlation_id
    ) VALUES (
      v_canonical_dept, p_business_date, v_summary, nullif(btrim(coalesce(p_exception_notes, '')), ''),
      v_actor_id, p_corrects_signoff_id, v_correlation_id
    )
    RETURNING * INTO v_signoff;
  EXCEPTION WHEN unique_violation THEN
    SELECT * INTO v_existing FROM public.production_day_end_signoffs WHERE correlation_id = v_correlation_id;
    IF FOUND THEN
      IF v_existing.department <> v_canonical_dept OR v_existing.business_date <> p_business_date THEN
        RAISE EXCEPTION 'correlation_id % is already in use by a different department or business date', v_correlation_id;
      END IF;
      RETURN v_existing;
    END IF;
    RAISE;
  END;

  PERFORM public.append_operational_event_v1(
    p_event_type := 'production_day_end_signed',
    p_entity_type := 'production_day_end_signoff',
    p_entity_id := v_signoff.id,
    p_title := 'Production day-end signed: ' || v_canonical_dept || ' (' || p_business_date::text || ')',
    p_source_application := 'production',
    p_correlation_id := v_correlation_id,
    p_actor_id := v_actor_id,
    p_actor_department := v_canonical_dept,
    p_severity := CASE WHEN v_signoff.exception_notes IS NOT NULL THEN 'warning' ELSE 'info' END,
    p_message := v_signoff.exception_notes,
    p_idempotency_key := 'production-day-end:' || v_signoff.id::text
  );

  RETURN v_signoff;
END;
$$;


REVOKE ALL ON FUNCTION public.submit_production_day_end(text,date,text,uuid,text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.submit_production_day_end(text,date,text,uuid,text) TO authenticated;
