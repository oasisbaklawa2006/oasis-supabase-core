-- Outlet booking of 3PGS stock.
--
-- Each outlet signs in with its own login and books stock held by the 3PGS
-- store. Bookings reuse inventory_reservations (demand_source_type 'outlet',
-- demand_reference = outlet code), so 3PGS stock keeps one set of books.
--
-- 'outlet_manager' is deliberately NOT part of is_staff_role(): internal staff
-- can read far more than an outlet needs. An outlet login reaches only the
-- functions below, and its outlet always comes from its account, never from
-- the caller.

CREATE TABLE public.inventory_outlets (
  code text PRIMARY KEY CHECK (code ~ '^[a-z0-9_-]+$'),
  name text NOT NULL,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.inventory_outlet_members (
  user_id uuid PRIMARY KEY REFERENCES public.users(id) ON DELETE CASCADE,
  outlet_code text NOT NULL REFERENCES public.inventory_outlets(code) ON DELETE RESTRICT,
  assigned_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
  assigned_at timestamptz NOT NULL DEFAULT now()
);

-- No policies: both tables are reached only through the functions below.
ALTER TABLE public.inventory_outlets ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.inventory_outlet_members ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.inventory_outlets, public.inventory_outlet_members FROM PUBLIC, anon, authenticated;

INSERT INTO public.inventory_outlets (code, name) VALUES
  ('ashokvihar', 'Ashok Vihar'),
  ('chanakyapuri', 'Chanakyapuri'),
  ('kamlanagar', 'Kamla Nagar'),
  ('moi', 'Mall of India, Noida'),
  ('nsp', 'Netaji Subhash Place'),
  ('patelnagar', 'East Patel Nagar'),
  ('pv', 'Paschim Vihar'),
  ('saket', 'Select Citywalk, Saket'),
  ('southex', 'South Extension');

INSERT INTO public.staff_provisionable_roles (role_key, description, requires_step_up, is_active)
VALUES ('outlet_manager', 'Outlet manager: books 3PGS stock for one outlet', false, true)
ON CONFLICT (role_key) DO NOTHING;

-- ---------------------------------------------------------------------------
-- Who is calling. Internal helpers, not callable by app users.
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.outlet_of_user_v1(p_user_id uuid)
RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT m.outlet_code
    FROM public.users u
    JOIN public.inventory_outlet_members m ON m.user_id = u.id
    JOIN public.inventory_outlets o ON o.code = m.outlet_code AND o.is_active
   WHERE u.id = p_user_id
     AND u.is_active IS TRUE
     AND u.deleted_at IS NULL
     AND lower(u.role) = 'outlet_manager';
$$;

CREATE FUNCTION public.is_3pgs_store_operator_v1(p_user_id uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT p_user_id IS NOT NULL
     AND public.is_internal_staff(p_user_id)
     AND public.can_access_b2b_inventory_store(p_user_id, '3PGS', 'manage');
$$;

REVOKE ALL ON FUNCTION public.outlet_of_user_v1(uuid), public.is_3pgs_store_operator_v1(uuid)
  FROM PUBLIC, anon, authenticated, service_role;

-- What the signed-in user may do here; drives which screen the app shows.
CREATE FUNCTION public.outlet_3pgs_context_v1()
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT jsonb_build_object(
    'outlet_code', o.code,
    'outlet_name', o.name,
    'is_store_operator', public.is_3pgs_store_operator_v1(auth.uid()),
    'can_assign_logins', EXISTS (
      SELECT 1 FROM public.users u
       WHERE u.id = auth.uid() AND u.is_active IS TRUE AND u.deleted_at IS NULL
         AND lower(u.role) IN ('super_admin', 'admin'))
  )
  FROM (SELECT public.outlet_of_user_v1(auth.uid()) AS code) me
  LEFT JOIN public.inventory_outlets o ON o.code = me.code;
$$;

CREATE FUNCTION public.outlet_3pgs_items_v1()
RETURNS TABLE (product_id uuid, sku text, product_name text, available_qty numeric)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $$
#variable_conflict use_column
BEGIN
  IF public.outlet_of_user_v1(auth.uid()) IS NULL
     AND NOT public.is_3pgs_store_operator_v1(auth.uid()) THEN
    RAISE EXCEPTION 'Not authorised to see 3PGS stock' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
    SELECT b.product_id, b.sku, p.name, greatest(b.available_qty, 0)
      FROM public.inventory_stock_balances b
      JOIN public.products p ON p.id = b.product_id AND p.is_active
     WHERE b.location_code = '3PGS'
     ORDER BY p.name, b.sku;
END;
$$;

-- Books p_qty for the caller's outlet: holds what is free now and leaves the
-- rest waiting. Replay-safe per correlation id.
CREATE FUNCTION public.book_outlet_3pgs_v1(
  p_product_id uuid,
  p_sku text,
  p_qty numeric,
  p_correlation_id text
) RETURNS public.inventory_reservations
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_actor uuid := auth.uid();
  v_outlet text := public.outlet_of_user_v1(auth.uid());
  v_correlation text := nullif(btrim(p_correlation_id), '');
  v_row public.inventory_reservations%ROWTYPE;
  v_available numeric;
  v_take numeric;
BEGIN
  IF v_outlet IS NULL THEN
    RAISE EXCEPTION 'This login is not linked to an outlet' USING ERRCODE = '42501';
  END IF;
  IF v_correlation IS NULL THEN
    RAISE EXCEPTION 'A correlation id is required' USING ERRCODE = '22023';
  END IF;
  IF p_qty IS NULL OR p_qty <= 0 OR p_qty > 100000 THEN
    RAISE EXCEPTION 'Quantity must be between 0 and 100000' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    p_product_id::text || ':' || p_sku || ':3PGS', 0));

  SELECT * INTO v_row FROM public.inventory_reservations WHERE correlation_id = v_correlation;
  IF FOUND THEN
    IF v_row.reserved_by IS DISTINCT FROM v_actor
       OR v_row.product_id IS DISTINCT FROM p_product_id
       OR v_row.sku IS DISTINCT FROM p_sku
       OR v_row.requested_qty IS DISTINCT FROM p_qty
       OR v_row.location_code IS DISTINCT FROM '3PGS'
       OR v_row.demand_source_type IS DISTINCT FROM 'outlet'
       OR v_row.demand_reference IS DISTINCT FROM v_outlet THEN
      RAISE EXCEPTION 'RESERVATION_CORRELATION_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN v_row;
  END IF;

  SELECT b.available_qty INTO v_available
    FROM public.inventory_stock_balances b
    JOIN public.products p ON p.id = b.product_id AND p.is_active
   WHERE b.product_id = p_product_id AND b.sku = p_sku AND b.location_code = '3PGS'
   FOR UPDATE OF b;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'The 3PGS store does not stock this item' USING ERRCODE = 'P0002';
  END IF;

  v_take := least(p_qty, greatest(v_available, 0));
  IF v_take > 0 THEN
    UPDATE public.inventory_stock_balances
       SET available_qty = available_qty - v_take, reserved_qty = reserved_qty + v_take,
           version = version + 1, updated_at = now()
     WHERE product_id = p_product_id AND sku = p_sku AND location_code = '3PGS';
  END IF;

  INSERT INTO public.inventory_reservations (
    reservation_number, product_id, sku, requested_qty, reserved_qty, reservation_status,
    reservation_priority, source_department, location_code, reserved_by, correlation_id,
    demand_source_type, demand_reference
  ) VALUES (
    'OUT-3PGS:' || v_correlation, p_product_id, p_sku, p_qty, v_take,
    CASE WHEN v_take >= p_qty THEN 'reserved' WHEN v_take > 0 THEN 'partially_reserved' ELSE 'pending' END,
    'normal', 'outlet', '3PGS', v_actor, v_correlation, 'outlet', v_outlet
  ) RETURNING * INTO v_row;

  IF v_take > 0 THEN
    INSERT INTO public.inventory_movements (
      movement_type, reservation_id, product_id, sku, quantity, source_location, actor_id, correlation_id, metadata
    ) VALUES (
      'reservation_created', v_row.id, p_product_id, p_sku, v_take, '3PGS', v_actor, v_correlation,
      jsonb_build_object('requested_qty', p_qty, 'demand_source_type', 'outlet', 'outlet_code', v_outlet)
    );
  END IF;

  RETURN v_row;
END;
$$;

-- The 3PGS store holds free stock for the waiting part of an outlet booking.
CREATE FUNCTION public.hold_outlet_3pgs_booking_v1(
  p_reservation_id uuid,
  p_correlation_id text
) RETURNS public.inventory_reservations
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_actor uuid := auth.uid();
  v_correlation text := nullif(btrim(p_correlation_id), '');
  v_row public.inventory_reservations%ROWTYPE;
  v_available numeric;
  v_open numeric;
  v_take numeric;
BEGIN
  IF NOT public.is_3pgs_store_operator_v1(v_actor) THEN
    RAISE EXCEPTION 'Not authorised to hold 3PGS stock' USING ERRCODE = '42501';
  END IF;
  IF v_correlation IS NULL THEN
    RAISE EXCEPTION 'A correlation id is required' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_row FROM public.inventory_reservations
   WHERE id = p_reservation_id AND demand_source_type = 'outlet' AND location_code = '3PGS'
   FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Outlet booking not found' USING ERRCODE = 'P0002'; END IF;

  IF EXISTS (SELECT 1 FROM public.inventory_movements
              WHERE correlation_id = v_correlation AND reservation_id = p_reservation_id
                AND movement_type = 'reservation_adjusted') THEN
    RETURN v_row;
  END IF;
  IF v_row.reservation_status NOT IN ('pending', 'partially_reserved') THEN RETURN v_row; END IF;
  v_open := v_row.requested_qty - v_row.reserved_qty - v_row.fulfilled_qty - v_row.released_qty;
  IF v_open <= 0 THEN RETURN v_row; END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    v_row.product_id::text || ':' || v_row.sku || ':3PGS', 0));
  SELECT available_qty INTO v_available FROM public.inventory_stock_balances
   WHERE product_id = v_row.product_id AND sku = v_row.sku AND location_code = '3PGS'
   FOR UPDATE;
  v_take := least(v_open, greatest(coalesce(v_available, 0), 0));
  IF v_take <= 0 THEN RETURN v_row; END IF;

  UPDATE public.inventory_stock_balances
     SET available_qty = available_qty - v_take, reserved_qty = reserved_qty + v_take,
         version = version + 1, updated_at = now()
   WHERE product_id = v_row.product_id AND sku = v_row.sku AND location_code = '3PGS';
  UPDATE public.inventory_reservations
     SET reserved_qty = reserved_qty + v_take,
         reservation_status = CASE WHEN v_take >= v_open THEN 'reserved' ELSE 'partially_reserved' END,
         updated_at = now()
   WHERE id = p_reservation_id
  RETURNING * INTO v_row;
  INSERT INTO public.inventory_movements (
    movement_type, reservation_id, product_id, sku, quantity, source_location, actor_id, correlation_id, metadata
  ) VALUES (
    'reservation_adjusted', v_row.id, v_row.product_id, v_row.sku, v_take, '3PGS', v_actor, v_correlation,
    jsonb_build_object('reason', 'covered_from_stock')
  );
  RETURN v_row;
END;
$$;

-- The 3PGS store sends held stock to the outlet. Receipted stock is tracked by
-- batch, and issue_rgs_stock needs the batches allocated and picked first; the
-- store role cannot call allocate_lots_to_reservation, so earliest-expiry
-- batches are allocated here.
CREATE FUNCTION public.send_outlet_3pgs_booking_v1(
  p_reservation_id uuid,
  p_qty numeric,
  p_correlation_id text
) RETURNS public.rgs_issue_events
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_actor uuid := auth.uid();
  v_correlation text := nullif(btrim(p_correlation_id), '');
  v_row public.inventory_reservations%ROWTYPE;
  v_issue public.rgs_issue_events%ROWTYPE;
  v_lot public.inventory_lot_positions%ROWTYPE;
  v_need numeric;
  v_take numeric;
BEGIN
  IF NOT public.is_3pgs_store_operator_v1(v_actor) THEN
    RAISE EXCEPTION 'Not authorised to send 3PGS stock' USING ERRCODE = '42501';
  END IF;
  IF v_correlation IS NULL THEN
    RAISE EXCEPTION 'A correlation id is required' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_row FROM public.inventory_reservations
   WHERE id = p_reservation_id AND demand_source_type = 'outlet' AND location_code = '3PGS'
   FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Outlet booking not found' USING ERRCODE = 'P0002'; END IF;

  SELECT * INTO v_issue FROM public.rgs_issue_events WHERE correlation_id = v_correlation;
  IF FOUND THEN
    IF v_issue.reservation_id IS DISTINCT FROM p_reservation_id THEN
      RAISE EXCEPTION 'RESERVATION_CORRELATION_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN v_issue;
  END IF;

  IF p_qty IS NULL OR p_qty <= 0 OR p_qty > v_row.reserved_qty THEN
    RAISE EXCEPTION 'Send quantity must be positive and cannot exceed the held quantity' USING ERRCODE = '22023';
  END IF;

  IF public.inventory_lot_positions_exist(v_row.product_id, v_row.sku, '3PGS') THEN
    PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
      v_row.product_id::text || ':' || v_row.sku || ':3PGS', 0));
    SELECT p_qty - coalesce(sum(allocated_qty), 0) INTO v_need
      FROM public.inventory_reservation_allocations
     WHERE reservation_id = p_reservation_id AND inventory_entity_type = 'lot_position'
       AND allocation_status = 'active';

    FOR v_lot IN
      SELECT * FROM public.select_inventory_lot_candidates(v_row.product_id, v_row.sku, '3PGS', 'fefo', NULL)
    LOOP
      EXIT WHEN v_need <= 0;
      SELECT * INTO v_lot FROM public.inventory_lot_positions WHERE id = v_lot.id FOR UPDATE;
      v_take := least(v_need, v_lot.available_qty);
      IF v_take <= 0 THEN CONTINUE; END IF;
      UPDATE public.inventory_lot_positions
         SET available_qty = available_qty - v_take, reserved_qty = reserved_qty + v_take,
             version = version + 1, updated_at = now()
       WHERE id = v_lot.id;
      INSERT INTO public.inventory_reservation_allocations (
        reservation_id, inventory_entity_type, inventory_entity_id, allocated_qty
      ) VALUES (p_reservation_id, 'lot_position', v_lot.id, v_take);
      INSERT INTO public.inventory_movements (
        movement_type, reservation_id, product_id, sku, quantity, source_location, actor_id,
        correlation_id, batch_lot, expiry_date, metadata
      ) VALUES (
        'lot_allocated', p_reservation_id, v_row.product_id, v_row.sku, v_take, '3PGS', v_actor,
        v_correlation || ':lot:' || v_lot.id::text, v_lot.batch_lot, v_lot.expiry_date,
        jsonb_build_object('lot_position_id', v_lot.id, 'selection_mode', 'fefo')
      );
      v_need := v_need - v_take;
    END LOOP;
    IF v_need > 0 THEN
      RAISE EXCEPTION 'Not enough in-date batch stock: short by %', v_need USING ERRCODE = '55000';
    END IF;

    PERFORM public.pick_rgs_reservation(p_reservation_id, p_qty, v_correlation || ':pick');
  END IF;

  RETURN public.issue_rgs_stock(p_reservation_id, p_qty, 'outlet', v_row.demand_reference, v_correlation);
END;
$$;

-- Cancels whatever has not been sent, including a booking with nothing held
-- yet (release_rgs_reservation cannot do that). Own outlet, or the 3PGS store.
CREATE FUNCTION public.cancel_outlet_3pgs_booking_v1(
  p_reservation_id uuid,
  p_correlation_id text
) RETURNS public.inventory_reservations
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_actor uuid := auth.uid();
  v_outlet text := public.outlet_of_user_v1(auth.uid());
  v_operator boolean := public.is_3pgs_store_operator_v1(auth.uid());
  v_correlation text := nullif(btrim(p_correlation_id), '');
  v_row public.inventory_reservations%ROWTYPE;
  v_picked numeric;
  v_rest numeric;
BEGIN
  IF v_outlet IS NULL AND NOT v_operator THEN
    RAISE EXCEPTION 'Not authorised to cancel outlet bookings' USING ERRCODE = '42501';
  END IF;
  IF v_correlation IS NULL THEN
    RAISE EXCEPTION 'A correlation id is required' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_row FROM public.inventory_reservations
   WHERE id = p_reservation_id AND demand_source_type = 'outlet' AND location_code = '3PGS'
     AND (v_operator OR demand_reference = v_outlet)
   FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Outlet booking not found' USING ERRCODE = 'P0002'; END IF;
  IF v_row.reservation_status NOT IN ('pending', 'partially_reserved', 'reserved') THEN
    RETURN v_row;
  END IF;

  SELECT coalesce(sum(quantity) FILTER (WHERE movement_type = 'stock_picked'), 0)
         - coalesce(sum(quantity) FILTER (WHERE movement_type = 'stock_issued'), 0)
    INTO v_picked
    FROM public.inventory_movements WHERE reservation_id = p_reservation_id;
  IF v_picked > 0 THEN
    RAISE EXCEPTION 'This booking is already picked and cannot be cancelled' USING ERRCODE = '55000';
  END IF;

  v_rest := v_row.requested_qty - v_row.fulfilled_qty - v_row.released_qty;

  IF v_row.reserved_qty > 0 THEN
    PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
      v_row.product_id::text || ':' || v_row.sku || ':3PGS', 0));
    IF EXISTS (SELECT 1 FROM public.inventory_reservation_allocations
                WHERE reservation_id = p_reservation_id AND inventory_entity_type = 'lot_position'
                  AND allocation_status = 'active') THEN
      PERFORM public.release_lot_allocations_from_reservation(p_reservation_id, v_row.reserved_qty, v_correlation);
    END IF;
    UPDATE public.inventory_stock_balances
       SET available_qty = available_qty + v_row.reserved_qty,
           reserved_qty = reserved_qty - v_row.reserved_qty,
           version = version + 1, updated_at = now()
     WHERE product_id = v_row.product_id AND sku = v_row.sku AND location_code = '3PGS';
    INSERT INTO public.inventory_movements (
      movement_type, reservation_id, product_id, sku, quantity, destination_location, actor_id, reason_code, correlation_id
    ) VALUES (
      'reservation_released', v_row.id, v_row.product_id, v_row.sku, v_row.reserved_qty, '3PGS',
      v_actor, 'outlet_booking_cancelled', v_correlation
    );
  END IF;

  UPDATE public.inventory_reservations
     SET reserved_qty = 0,
         released_qty = released_qty + v_rest,
         reservation_status = CASE WHEN fulfilled_qty > 0 THEN 'released' ELSE 'cancelled' END,
         updated_at = now()
   WHERE id = p_reservation_id
  RETURNING * INTO v_row;

  INSERT INTO public.audit_logs (actor_id, module_name, entity_name, entity_id, action_type, new_value, risk_level)
  VALUES (v_actor, 'Inventory', 'inventory_reservations', p_reservation_id::text, 'OUTLET_BOOKING_CANCELLED',
    jsonb_build_object('outlet_code', v_row.demand_reference, 'cancelled_qty', v_rest), 'normal');

  RETURN v_row;
END;
$$;

-- An outlet sees its own bookings; the 3PGS store sees every outlet's.
CREATE FUNCTION public.list_outlet_3pgs_bookings_v1()
RETURNS TABLE (
  reservation_id uuid,
  outlet_code text,
  outlet_name text,
  product_id uuid,
  sku text,
  product_name text,
  requested_qty numeric,
  held_qty numeric,
  sent_qty numeric,
  cancelled_qty numeric,
  waiting_qty numeric,
  status text,
  booked_at timestamptz,
  unconfirmed jsonb
)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $$
#variable_conflict use_column
DECLARE
  v_outlet text := public.outlet_of_user_v1(auth.uid());
  v_operator boolean := public.is_3pgs_store_operator_v1(auth.uid());
BEGIN
  IF v_outlet IS NULL AND NOT v_operator THEN
    RAISE EXCEPTION 'Not authorised to see outlet bookings' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
    SELECT r.id, r.demand_reference, coalesce(o.name, r.demand_reference), r.product_id, r.sku, p.name,
           r.requested_qty, r.reserved_qty, r.fulfilled_qty, r.released_qty,
           CASE WHEN r.reservation_status IN ('pending', 'partially_reserved')
                THEN greatest(r.requested_qty - r.reserved_qty - r.fulfilled_qty - r.released_qty, 0)
                ELSE 0 END,
           r.reservation_status, r.created_at,
           coalesce((SELECT jsonb_agg(jsonb_build_object('issue_id', e.id, 'qty', e.issued_qty) ORDER BY e.issued_at)
                       FROM public.rgs_issue_events e
                      WHERE e.reservation_id = r.id AND e.status = 'issued'), '[]'::jsonb)
      FROM public.inventory_reservations r
      LEFT JOIN public.inventory_outlets o ON o.code = r.demand_reference
      LEFT JOIN public.products p ON p.id = r.product_id
     WHERE r.demand_source_type = 'outlet' AND r.location_code = '3PGS'
       AND (v_operator OR r.demand_reference = v_outlet)
     ORDER BY (r.reservation_status IN ('pending', 'partially_reserved', 'reserved')) DESC, r.created_at DESC
     LIMIT 200;
END;
$$;

-- The outlet records what arrived. A different quantity is kept as a variance.
CREATE FUNCTION public.confirm_outlet_3pgs_receipt_v1(
  p_issue_id uuid,
  p_received_qty numeric,
  p_correlation_id text
) RETURNS public.rgs_issue_events
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_actor uuid := auth.uid();
  v_outlet text := public.outlet_of_user_v1(auth.uid());
  v_correlation text := nullif(btrim(p_correlation_id), '');
  v_issue public.rgs_issue_events%ROWTYPE;
BEGIN
  IF v_outlet IS NULL THEN
    RAISE EXCEPTION 'This login is not linked to an outlet' USING ERRCODE = '42501';
  END IF;
  IF v_correlation IS NULL THEN
    RAISE EXCEPTION 'A correlation id is required' USING ERRCODE = '22023';
  END IF;

  SELECT e.* INTO v_issue
    FROM public.rgs_issue_events e
    JOIN public.inventory_reservations r ON r.id = e.reservation_id
   WHERE e.id = p_issue_id AND r.demand_source_type = 'outlet' AND r.demand_reference = v_outlet
   FOR UPDATE OF e;
  IF NOT FOUND THEN RAISE EXCEPTION 'Delivery not found' USING ERRCODE = 'P0002'; END IF;
  IF p_received_qty IS NULL OR p_received_qty < 0 OR p_received_qty > v_issue.issued_qty THEN
    RAISE EXCEPTION 'Received quantity must be between 0 and the quantity sent' USING ERRCODE = '22023';
  END IF;
  IF v_issue.status <> 'issued' THEN
    IF v_issue.acknowledged_correlation_id = v_correlation THEN RETURN v_issue; END IF;
    RAISE EXCEPTION 'This delivery is already confirmed' USING ERRCODE = '55000';
  END IF;

  UPDATE public.rgs_issue_events
     SET acknowledged_qty = p_received_qty, acknowledged_by = v_actor, acknowledged_at = now(),
         acknowledged_correlation_id = v_correlation,
         status = CASE WHEN p_received_qty = issued_qty THEN 'acknowledged' ELSE 'variance' END
   WHERE id = p_issue_id
  RETURNING * INTO v_issue;
  RETURN v_issue;
END;
$$;

-- Admin: link a login to an outlet (NULL removes the link).
CREATE FUNCTION public.assign_outlet_login_v1(p_user_id uuid, p_outlet_code text)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_actor uuid := auth.uid();
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.users u WHERE u.id = v_actor AND u.is_active IS TRUE
                   AND u.deleted_at IS NULL AND lower(u.role) IN ('super_admin', 'admin')) THEN
    RAISE EXCEPTION 'Not authorised to assign outlet logins' USING ERRCODE = '42501';
  END IF;

  IF p_outlet_code IS NULL THEN
    DELETE FROM public.inventory_outlet_members WHERE user_id = p_user_id;
  ELSE
    IF NOT EXISTS (SELECT 1 FROM public.users u WHERE u.id = p_user_id AND lower(u.role) = 'outlet_manager') THEN
      RAISE EXCEPTION 'That login is not an outlet manager' USING ERRCODE = '22023';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.inventory_outlets o WHERE o.code = p_outlet_code AND o.is_active) THEN
      RAISE EXCEPTION 'Unknown outlet' USING ERRCODE = '22023';
    END IF;
    INSERT INTO public.inventory_outlet_members (user_id, outlet_code, assigned_by)
    VALUES (p_user_id, p_outlet_code, v_actor)
    ON CONFLICT (user_id) DO UPDATE
      SET outlet_code = excluded.outlet_code, assigned_by = excluded.assigned_by, assigned_at = now();
  END IF;

  INSERT INTO public.audit_logs (actor_id, module_name, entity_name, entity_id, action_type, new_value, risk_level)
  VALUES (v_actor, 'UserAdmin', 'inventory_outlet_members', p_user_id::text, 'OUTLET_LOGIN_ASSIGNED',
    jsonb_build_object('outlet_code', p_outlet_code), 'normal');
END;
$$;

-- Admin: outlets with the logins linked to each, plus outlet logins not linked yet.
CREATE FUNCTION public.list_outlet_logins_v1()
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.users u WHERE u.id = auth.uid() AND u.is_active IS TRUE
                   AND u.deleted_at IS NULL AND lower(u.role) IN ('super_admin', 'admin')) THEN
    RAISE EXCEPTION 'Not authorised to see outlet logins' USING ERRCODE = '42501';
  END IF;
  RETURN jsonb_build_object(
    'outlets', coalesce((SELECT jsonb_agg(jsonb_build_object('code', o.code, 'name', o.name) ORDER BY o.name)
                           FROM public.inventory_outlets o WHERE o.is_active), '[]'::jsonb),
    'logins', coalesce((SELECT jsonb_agg(jsonb_build_object(
                           'user_id', u.id, 'email', u.email, 'outlet_code', m.outlet_code) ORDER BY u.email)
                          FROM public.users u
                          LEFT JOIN public.inventory_outlet_members m ON m.user_id = u.id
                         WHERE lower(u.role) = 'outlet_manager' AND u.is_active AND u.deleted_at IS NULL), '[]'::jsonb)
  );
END;
$$;

REVOKE ALL ON FUNCTION
  public.outlet_3pgs_context_v1(),
  public.outlet_3pgs_items_v1(),
  public.book_outlet_3pgs_v1(uuid, text, numeric, text),
  public.hold_outlet_3pgs_booking_v1(uuid, text),
  public.cancel_outlet_3pgs_booking_v1(uuid, text),
  public.send_outlet_3pgs_booking_v1(uuid, numeric, text),
  public.list_outlet_3pgs_bookings_v1(),
  public.confirm_outlet_3pgs_receipt_v1(uuid, numeric, text),
  public.assign_outlet_login_v1(uuid, text),
  public.list_outlet_logins_v1()
FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION
  public.outlet_3pgs_context_v1(),
  public.outlet_3pgs_items_v1(),
  public.book_outlet_3pgs_v1(uuid, text, numeric, text),
  public.hold_outlet_3pgs_booking_v1(uuid, text),
  public.cancel_outlet_3pgs_booking_v1(uuid, text),
  public.send_outlet_3pgs_booking_v1(uuid, numeric, text),
  public.list_outlet_3pgs_bookings_v1(),
  public.confirm_outlet_3pgs_receipt_v1(uuid, numeric, text),
  public.assign_outlet_login_v1(uuid, text),
  public.list_outlet_logins_v1()
TO authenticated;
