-- Ready Goods: let stock that was made for an order reach that order.
--
-- Two gaps stop an order after production:
--
-- 1. b2b_order_availability joins b2b_inventory_item_profiles. That table is empty in Production and no screen or
--    function fills it, so the Ready Goods page shows no stock however much is accepted. Finished goods accepted into
--    FINISHED_GOODS are goods made for sale, so a missing profile no longer hides them. A profile that exists still
--    decides, and other stores still need one.
--
-- 2. reserve_rgs_stock is replay-safe per order line. When stock is short it leaves a pending reservation and the
--    shortage goes to production; when the goods come back, calling it again returns the same pending reservation, so
--    nothing can be reserved, picked or issued for the order. cover_rgs_reservation_from_stock_v1 reserves the missing
--    part of an existing reservation from stock that is available now.

BEGIN;

CREATE OR REPLACE VIEW public.b2b_order_availability
WITH (security_invoker = true) AS
SELECT balance.id AS balance_id,
       balance.product_id,
       balance.sku,
       balance.location_code AS store_code,
       coalesce(profile.item_class, 'oasis_manufactured_finished') AS item_class,
       coalesce(profile.b2b_saleable, true) AS b2b_saleable,
       coalesce(profile.provenance_required, false) AS provenance_required,
       balance.available_qty,
       balance.reserved_qty,
       balance.damaged_qty,
       balance.expired_qty,
       balance.quarantine_qty,
       greatest(balance.available_qty, 0::numeric) AS available_for_b2b_qty,
       balance.damaged_qty + balance.expired_qty + balance.quarantine_qty AS unavailable_qty,
       balance.version,
       balance.updated_at
  FROM public.inventory_stock_balances balance
  JOIN public.b2b_inventory_stores store
    ON store.store_code = balance.location_code AND store.active
  LEFT JOIN public.b2b_inventory_item_profiles profile
    ON profile.product_id = balance.product_id AND profile.sku = balance.sku
 WHERE coalesce(profile.b2b_relevant, balance.location_code = 'FINISHED_GOODS');

CREATE OR REPLACE FUNCTION public.cover_rgs_reservation_from_stock_v1(
  p_reservation_id uuid,
  p_correlation_id text
) RETURNS public.inventory_reservations
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_role text;
  v_correlation text := nullif(btrim(p_correlation_id), '');
  v_reservation public.inventory_reservations%ROWTYPE;
  v_available numeric;
  v_open numeric;
  v_take numeric;
BEGIN
  SELECT u.role INTO v_role FROM public.users u WHERE u.id = v_actor_id AND u.is_active IS TRUE;
  IF v_actor_id IS NULL
     OR NOT (coalesce(public.is_inventory_manage_role(v_role), false)
             OR coalesce(public.is_inventory_receive_role(v_role), false)) THEN
    RAISE EXCEPTION 'Not authorised to reserve RGS stock' USING ERRCODE = '42501';
  END IF;
  IF v_correlation IS NULL THEN
    RAISE EXCEPTION 'A correlation id is required' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_reservation FROM public.inventory_reservations WHERE id = p_reservation_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Reservation not found' USING ERRCODE = 'P0002'; END IF;
  PERFORM public.assert_inventory_store_mutation_access(v_actor_id, v_reservation.location_code);

  -- A repeated call returns what the first one did.
  IF EXISTS (
    SELECT 1 FROM public.inventory_movements m
     WHERE m.correlation_id = v_correlation AND m.reservation_id = p_reservation_id
       AND m.movement_type = 'reservation_adjusted'
  ) THEN
    RETURN v_reservation;
  END IF;

  IF v_reservation.reservation_status NOT IN ('pending', 'partially_reserved') THEN
    RETURN v_reservation;
  END IF;
  v_open := v_reservation.requested_qty - v_reservation.reserved_qty
            - v_reservation.fulfilled_qty - v_reservation.released_qty;
  IF v_open <= 0 THEN RETURN v_reservation; END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    v_reservation.product_id::text || ':' || v_reservation.sku || ':' || v_reservation.location_code, 0));
  SELECT b.available_qty INTO v_available
    FROM public.inventory_stock_balances b
   WHERE b.product_id = v_reservation.product_id AND b.sku = v_reservation.sku
     AND b.location_code = v_reservation.location_code
   FOR UPDATE;

  v_take := least(v_open, greatest(coalesce(v_available, 0), 0));
  -- Order lines are held in whole sealed packs, exactly as reserve_rgs_stock does.
  IF v_reservation.order_conversion_v1->>'conversion_status' = 'CONFIRMED' THEN v_take := floor(v_take); END IF;
  IF v_take <= 0 THEN RETURN v_reservation; END IF;

  UPDATE public.inventory_stock_balances
     SET available_qty = available_qty - v_take, reserved_qty = reserved_qty + v_take,
         version = version + 1, updated_at = now()
   WHERE product_id = v_reservation.product_id AND sku = v_reservation.sku
     AND location_code = v_reservation.location_code;

  UPDATE public.inventory_reservations
     SET reserved_qty = reserved_qty + v_take,
         reservation_status = CASE WHEN v_take >= v_open THEN 'reserved' ELSE 'partially_reserved' END,
         updated_at = now()
   WHERE id = p_reservation_id
  RETURNING * INTO v_reservation;

  INSERT INTO public.inventory_movements (
    movement_type, reservation_id, product_id, sku, quantity, source_location, actor_id, correlation_id, metadata
  ) VALUES (
    'reservation_adjusted', p_reservation_id, v_reservation.product_id, v_reservation.sku, v_take,
    v_reservation.location_code, v_actor_id, v_correlation, jsonb_build_object('reason', 'covered_from_stock')
  );
  RETURN v_reservation;
END;
$$;

REVOKE ALL ON FUNCTION public.cover_rgs_reservation_from_stock_v1(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cover_rgs_reservation_from_stock_v1(uuid, text) TO authenticated;

COMMENT ON FUNCTION public.cover_rgs_reservation_from_stock_v1(uuid, text) IS
  'Reserves the still-missing part of an existing Ready Goods reservation from stock available now. Replay-safe per correlation id.';

COMMIT;
