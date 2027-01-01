-- Booking from the 3PGS catalogue by outlets and sales staff.
--
-- Outlets sign in with their own login; sales staff use theirs. A booking holds
-- what is free and raises a procurement requirement for the rest. Bookings
-- reuse inventory_reservations (outlets: demand_source_type 'outlet',
-- demand_reference = outlet code; sales: 'internal', 'sales:<user id>') and
-- requirements reuse b2b_procurement_requirements, so 3PGS keeps one set of books.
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

-- What can be booked. The 3PGS store holds more than this; only what it lists
-- here is offered. 'limited' is imported stock that cannot be bought again at
-- short notice; 'replenishable' is made or sourced locally, with a lead time.
CREATE TABLE public.inventory_booking_catalogue (
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
  sku text NOT NULL,
  item_kind text NOT NULL CHECK (item_kind IN ('packing', 'gift')),
  supply_type text NOT NULL CHECK (supply_type IN ('limited', 'replenishable')),
  lead_time_days integer CHECK (lead_time_days BETWEEN 1 AND 90),
  is_listed boolean NOT NULL DEFAULT true,
  updated_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (product_id, sku),
  CHECK ((supply_type = 'replenishable') = (lead_time_days IS NOT NULL))
);
ALTER TABLE public.inventory_booking_catalogue ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.inventory_booking_catalogue FROM PUBLIC, anon, authenticated;

-- What a booking is for, which the reservation itself has no room for.
CREATE TABLE public.inventory_booking_details (
  reservation_id uuid PRIMARY KEY REFERENCES public.inventory_reservations(id) ON DELETE CASCADE,
  order_number text NOT NULL CHECK (char_length(order_number) BETWEEN 1 AND 60),
  dispatch_date date NOT NULL,
  note text CHECK (char_length(note) <= 500)
);
ALTER TABLE public.inventory_booking_details ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.inventory_booking_details FROM PUBLIC, anon, authenticated;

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

CREATE FUNCTION public.is_3pgs_sales_booker_v1(p_user_id uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT p_user_id IS NOT NULL
     AND upper(coalesce(public.get_user_role(p_user_id), ''))
         IN ('SALES', 'SALES_EXEC', 'SALES_EXECUTIVE', 'SALES_MANAGER');
$$;

-- Whose bookings these are: the outlet code, 'sales:<user id>', or NULL.
CREATE FUNCTION public.booking_party_3pgs_v1(p_user_id uuid)
RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT coalesce(
    public.outlet_of_user_v1(p_user_id),
    CASE WHEN public.is_3pgs_sales_booker_v1(p_user_id) THEN 'sales:' || p_user_id::text END);
$$;

CREATE FUNCTION public.is_3pgs_booking_v1(r public.inventory_reservations)
RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path = ''
AS $$
  SELECT r.location_code = '3PGS'
     AND (r.reservation_number LIKE 'OUT-3PGS:%' OR r.reservation_number LIKE 'SAL-3PGS:%');
$$;

-- The store, the booking's own party, or a sales manager over any sales booking.
CREATE FUNCTION public.can_see_3pgs_booking_v1(p_user_id uuid, p_party text)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT public.is_3pgs_store_operator_v1(p_user_id)
      OR coalesce(p_party = public.booking_party_3pgs_v1(p_user_id), false)
      OR (p_party LIKE 'sales:%' AND upper(coalesce(public.get_user_role(p_user_id), '')) = 'SALES_MANAGER');
$$;

-- Keeps one procurement requirement per booking equal to what is still not
-- held. One that a vendor or receipt is already on is left to the store.
CREATE FUNCTION public.sync_3pgs_booking_requirement_v1(p_reservation_id uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_row public.inventory_reservations%ROWTYPE;
  v_key text := 'REQ-3PGS:' || p_reservation_id::text;
  v_short numeric;
BEGIN
  SELECT * INTO v_row FROM public.inventory_reservations WHERE id = p_reservation_id;
  v_short := CASE WHEN v_row.reservation_status IN ('pending', 'partially_reserved')
                  THEN v_row.requested_qty - v_row.reserved_qty - v_row.fulfilled_qty - v_row.released_qty
                  ELSE 0 END;
  IF v_short > 0 AND NOT EXISTS (
       SELECT 1 FROM public.inventory_booking_catalogue c
        WHERE c.product_id = v_row.product_id AND c.sku = v_row.sku AND c.supply_type = 'limited') THEN
    INSERT INTO public.b2b_procurement_requirements AS q (
      requirement_number, source_type, source_reference, product_id, sku,
      destination_store_code, shortage_qty, raised_by, correlation_id
    ) VALUES (
      v_key, 'inventory_reservation', v_row.reservation_number, v_row.product_id, v_row.sku,
      '3PGS', v_short, v_row.reserved_by, v_key
    )
    ON CONFLICT (correlation_id) DO UPDATE SET shortage_qty = excluded.shortage_qty, updated_at = now()
     WHERE q.status = 'open' AND q.fulfilled_qty = 0;
  ELSE
    UPDATE public.b2b_procurement_requirements
       SET status = 'cancelled', updated_at = now()
     WHERE correlation_id = v_key AND status = 'open' AND fulfilled_qty = 0;
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION
  public.outlet_of_user_v1(uuid), public.is_3pgs_store_operator_v1(uuid),
  public.is_3pgs_sales_booker_v1(uuid), public.booking_party_3pgs_v1(uuid),
  public.is_3pgs_booking_v1(public.inventory_reservations),
  public.can_see_3pgs_booking_v1(uuid, text), public.sync_3pgs_booking_requirement_v1(uuid)
  FROM PUBLIC, anon, authenticated, service_role;

-- What the signed-in user may do here; drives which screen the app shows.
CREATE FUNCTION public.booking_3pgs_context_v1()
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT jsonb_build_object(
    'outlet_code', o.code,
    'outlet_name', o.name,
    'is_sales_booker', o.code IS NULL AND public.is_3pgs_sales_booker_v1(auth.uid()),
    'is_store_operator', public.is_3pgs_store_operator_v1(auth.uid()),
    'can_assign_logins', EXISTS (
      SELECT 1 FROM public.users u
       WHERE u.id = auth.uid() AND u.is_active IS TRUE AND u.deleted_at IS NULL
         AND lower(u.role) IN ('super_admin', 'admin'))
  )
  FROM (SELECT public.outlet_of_user_v1(auth.uid()) AS code) me
  LEFT JOIN public.inventory_outlets o ON o.code = me.code;
$$;

-- The catalogue, listed even with nothing free so that it can be asked for.
CREATE FUNCTION public.booking_3pgs_items_v1()
RETURNS TABLE (
  product_id uuid, sku text, product_name text, available_qty numeric,
  item_kind text, supply_type text, lead_time_days integer, image_url text
)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $$
#variable_conflict use_column
BEGIN
  IF public.booking_party_3pgs_v1(auth.uid()) IS NULL
     AND NOT public.is_3pgs_store_operator_v1(auth.uid()) THEN
    RAISE EXCEPTION 'Not authorised to see 3PGS stock' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
    SELECT c.product_id, c.sku, p.name, greatest(coalesce(b.available_qty, 0), 0),
           c.item_kind, c.supply_type, c.lead_time_days,
           coalesce(nullif(btrim(p.hero_image_url), ''), nullif(btrim(p.image_url), ''))
      FROM public.inventory_booking_catalogue c
      JOIN public.products p ON p.id = c.product_id AND p.is_active
      LEFT JOIN public.inventory_stock_balances b
        ON b.product_id = c.product_id AND b.sku = c.sku AND b.location_code = '3PGS'
     WHERE c.is_listed
     ORDER BY c.item_kind DESC, p.name, c.sku;
END;
$$;

-- Books p_qty for the caller's outlet or for the sales person: holds what is
-- free now and, for replenishable items, raises a requirement for the rest. A
-- limited edition cannot be booked beyond what is free. Replay-safe per
-- correlation id.
CREATE FUNCTION public.book_3pgs_stock_v1(
  p_product_id uuid,
  p_sku text,
  p_qty numeric,
  p_correlation_id text,
  p_order_number text,
  p_dispatch_date date,
  p_note text DEFAULT NULL
) RETURNS public.inventory_reservations
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_actor uuid := auth.uid();
  v_outlet text := public.outlet_of_user_v1(auth.uid());
  v_party text := public.booking_party_3pgs_v1(auth.uid());
  v_source text := CASE WHEN public.outlet_of_user_v1(auth.uid()) IS NULL THEN 'internal' ELSE 'outlet' END;
  v_correlation text := nullif(btrim(p_correlation_id), '');
  v_note text := nullif(btrim(p_note), '');
  v_order text := nullif(btrim(p_order_number), '');
  v_row public.inventory_reservations%ROWTYPE;
  v_available numeric;
  v_take numeric;
  v_supply text;
BEGIN
  IF v_party IS NULL THEN
    RAISE EXCEPTION 'This login cannot book 3PGS stock' USING ERRCODE = '42501';
  END IF;
  IF v_correlation IS NULL THEN
    RAISE EXCEPTION 'A correlation id is required' USING ERRCODE = '22023';
  END IF;
  IF v_order IS NULL OR char_length(v_order) > 60 THEN
    RAISE EXCEPTION 'Enter the order number this booking is for' USING ERRCODE = '22023';
  END IF;
  IF p_dispatch_date IS NULL THEN
    RAISE EXCEPTION 'Enter the date of dispatch' USING ERRCODE = '22023';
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
       OR v_row.demand_source_type IS DISTINCT FROM v_source
       OR v_row.demand_reference IS DISTINCT FROM v_party
       OR NOT EXISTS (SELECT 1 FROM public.inventory_booking_details d
                       WHERE d.reservation_id = v_row.id
                         AND d.order_number = v_order AND d.dispatch_date = p_dispatch_date) THEN
      RAISE EXCEPTION 'RESERVATION_CORRELATION_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN v_row;
  END IF;

  -- Checked after the replay, so a retry that crosses midnight still succeeds.
  IF p_dispatch_date < (now() AT TIME ZONE 'Asia/Kolkata')::date THEN
    RAISE EXCEPTION 'The date of dispatch cannot be in the past' USING ERRCODE = '22023';
  END IF;

  SELECT c.supply_type INTO v_supply
    FROM public.inventory_booking_catalogue c
    JOIN public.products p ON p.id = c.product_id AND p.is_active
   WHERE c.product_id = p_product_id AND c.sku = p_sku AND c.is_listed;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'This item is not in the booking catalogue' USING ERRCODE = 'P0002';
  END IF;
  SELECT b.available_qty INTO v_available
    FROM public.inventory_stock_balances b
   WHERE b.product_id = p_product_id AND b.sku = p_sku AND b.location_code = '3PGS'
   FOR UPDATE OF b;
  IF v_supply = 'limited' AND p_qty > greatest(coalesce(v_available, 0), 0) THEN
    RAISE EXCEPTION 'Limited edition: only % free to book', greatest(coalesce(v_available, 0), 0)
      USING ERRCODE = '55000';
  END IF;

  v_take := least(p_qty, greatest(coalesce(v_available, 0), 0));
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
    CASE WHEN v_outlet IS NULL THEN 'SAL-3PGS:' ELSE 'OUT-3PGS:' END || v_correlation,
    p_product_id, p_sku, p_qty, v_take,
    CASE WHEN v_take >= p_qty THEN 'reserved' WHEN v_take > 0 THEN 'partially_reserved' ELSE 'pending' END,
    'normal', CASE WHEN v_outlet IS NULL THEN 'sales' ELSE 'outlet' END, '3PGS', v_actor, v_correlation,
    v_source, v_party
  ) RETURNING * INTO v_row;

  INSERT INTO public.inventory_booking_details (reservation_id, order_number, dispatch_date, note)
  VALUES (v_row.id, v_order, p_dispatch_date, v_note);

  IF v_take > 0 THEN
    INSERT INTO public.inventory_movements (
      movement_type, reservation_id, product_id, sku, quantity, source_location, actor_id, correlation_id, metadata
    ) VALUES (
      'reservation_created', v_row.id, p_product_id, p_sku, v_take, '3PGS', v_actor, v_correlation,
      jsonb_build_object('requested_qty', p_qty, 'demand_source_type', v_source, 'booked_for', v_party)
    );
  END IF;

  PERFORM public.sync_3pgs_booking_requirement_v1(v_row.id);
  RETURN v_row;
END;
$$;

-- The 3PGS store holds free stock for the waiting part of an outlet booking.
CREATE FUNCTION public.hold_3pgs_booking_v1(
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
   WHERE id = p_reservation_id AND public.is_3pgs_booking_v1(inventory_reservations)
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
  PERFORM public.sync_3pgs_booking_requirement_v1(v_row.id);
  RETURN v_row;
END;
$$;

-- The 3PGS store sends held stock to the outlet. Receipted stock is tracked by
-- batch, and issue_rgs_stock needs the batches allocated and picked first; the
-- store role cannot call allocate_lots_to_reservation, so earliest-expiry
-- batches are allocated here.
CREATE FUNCTION public.send_3pgs_booking_v1(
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
   WHERE id = p_reservation_id AND public.is_3pgs_booking_v1(inventory_reservations)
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

  RETURN public.issue_rgs_stock(
    p_reservation_id, p_qty, v_row.demand_source_type, v_row.demand_reference, v_correlation);
END;
$$;

-- Cancels whatever has not been sent, including a booking with nothing held
-- yet (release_rgs_reservation cannot do that). Own booking, or the 3PGS store.
CREATE FUNCTION public.cancel_3pgs_booking_v1(
  p_reservation_id uuid,
  p_correlation_id text
) RETURNS public.inventory_reservations
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_actor uuid := auth.uid();
  v_party text := public.booking_party_3pgs_v1(auth.uid());
  v_operator boolean := public.is_3pgs_store_operator_v1(auth.uid());
  v_correlation text := nullif(btrim(p_correlation_id), '');
  v_row public.inventory_reservations%ROWTYPE;
  v_picked numeric;
  v_rest numeric;
BEGIN
  IF v_party IS NULL AND NOT v_operator THEN
    RAISE EXCEPTION 'Not authorised to cancel bookings' USING ERRCODE = '42501';
  END IF;
  IF v_correlation IS NULL THEN
    RAISE EXCEPTION 'A correlation id is required' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_row FROM public.inventory_reservations
   WHERE id = p_reservation_id AND public.is_3pgs_booking_v1(inventory_reservations)
     AND public.can_see_3pgs_booking_v1(v_actor, demand_reference)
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
    jsonb_build_object('booked_for', v_row.demand_reference, 'cancelled_qty', v_rest), 'normal');

  PERFORM public.sync_3pgs_booking_requirement_v1(v_row.id);
  RETURN v_row;
END;
$$;

-- Bookers see their own; a sales manager sees all sales bookings; the 3PGS
-- store sees everything.
CREATE FUNCTION public.list_3pgs_bookings_v1()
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
  unconfirmed jsonb,
  order_number text,
  dispatch_date date,
  note text,
  requirement_status text,
  expected_at timestamptz,
  is_mine boolean
)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $$
#variable_conflict use_column
DECLARE
  v_party text := public.booking_party_3pgs_v1(auth.uid());
  v_operator boolean := public.is_3pgs_store_operator_v1(auth.uid());
BEGIN
  IF v_party IS NULL AND NOT v_operator THEN
    RAISE EXCEPTION 'Not authorised to see bookings' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
    SELECT r.id, r.demand_reference,
           coalesce(o.name,
             'Sales: ' || coalesce(nullif(btrim(u.full_name), ''), nullif(btrim(u.name), ''), u.email),
             r.demand_reference), r.product_id, r.sku, p.name,
           r.requested_qty, r.reserved_qty, r.fulfilled_qty, r.released_qty,
           CASE WHEN r.reservation_status IN ('pending', 'partially_reserved')
                THEN greatest(r.requested_qty - r.reserved_qty - r.fulfilled_qty - r.released_qty, 0)
                ELSE 0 END,
           r.reservation_status, r.created_at,
           coalesce((SELECT jsonb_agg(jsonb_build_object('issue_id', e.id, 'qty', e.issued_qty) ORDER BY e.issued_at)
                       FROM public.rgs_issue_events e
                      WHERE e.reservation_id = r.id AND e.status = 'issued'), '[]'::jsonb),
           d.order_number, d.dispatch_date, d.note, q.status, q.expected_at,
           coalesce(r.demand_reference = v_party, false)
      FROM public.inventory_reservations r
      LEFT JOIN public.inventory_booking_details d ON d.reservation_id = r.id
      LEFT JOIN public.b2b_procurement_requirements q ON q.correlation_id = 'REQ-3PGS:' || r.id::text
      LEFT JOIN public.users u ON r.demand_reference = 'sales:' || u.id::text
      LEFT JOIN public.inventory_outlets o ON o.code = r.demand_reference
      LEFT JOIN public.products p ON p.id = r.product_id
     WHERE public.is_3pgs_booking_v1(r)
       AND public.can_see_3pgs_booking_v1(auth.uid(), r.demand_reference)
     ORDER BY (r.reservation_status IN ('pending', 'partially_reserved', 'reserved')) DESC,
              CASE WHEN r.reservation_status IN ('pending', 'partially_reserved', 'reserved') THEN d.dispatch_date END,
              r.created_at DESC
     LIMIT 200;
END;
$$;

-- Whoever booked records what arrived. A different quantity is kept as a variance.
CREATE FUNCTION public.confirm_3pgs_receipt_v1(
  p_issue_id uuid,
  p_received_qty numeric,
  p_correlation_id text
) RETURNS public.rgs_issue_events
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_actor uuid := auth.uid();
  v_party text := public.booking_party_3pgs_v1(auth.uid());
  v_correlation text := nullif(btrim(p_correlation_id), '');
  v_issue public.rgs_issue_events%ROWTYPE;
BEGIN
  IF v_party IS NULL THEN
    RAISE EXCEPTION 'This login cannot book 3PGS stock' USING ERRCODE = '42501';
  END IF;
  IF v_correlation IS NULL THEN
    RAISE EXCEPTION 'A correlation id is required' USING ERRCODE = '22023';
  END IF;

  SELECT e.* INTO v_issue
    FROM public.rgs_issue_events e
    JOIN public.inventory_reservations r ON r.id = e.reservation_id
   WHERE e.id = p_issue_id AND public.is_3pgs_booking_v1(r) AND r.demand_reference = v_party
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

-- The store keeps the catalogue. Without it there is nothing to ask for; goods
-- receiving brings the stock in.
CREATE FUNCTION public.list_3pgs_catalogue_candidates_v1(p_search text)
RETURNS TABLE (product_id uuid, sku text, product_name text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $$
#variable_conflict use_column
BEGIN
  IF NOT public.is_3pgs_store_operator_v1(auth.uid()) THEN
    RAISE EXCEPTION 'Not authorised to keep the booking catalogue' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
    SELECT p.id, p.sku, p.name FROM public.products p
     WHERE p.is_active AND nullif(btrim(p.sku), '') IS NOT NULL
       AND (p.name ILIKE '%' || coalesce(btrim(p_search), '') || '%'
            OR p.sku ILIKE '%' || coalesce(btrim(p_search), '') || '%')
       AND NOT EXISTS (SELECT 1 FROM public.inventory_booking_catalogue c
                        WHERE c.product_id = p.id AND c.sku = p.sku AND c.is_listed)
     ORDER BY p.name LIMIT 20;
END;
$$;

-- Adds an item, or changes how one is classified.
CREATE FUNCTION public.save_3pgs_catalogue_item_v1(
  p_product_id uuid,
  p_item_kind text,
  p_supply_type text,
  p_lead_time_days integer DEFAULT NULL
) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_actor uuid := auth.uid();
  v_sku text;
  v_lead integer;
BEGIN
  IF NOT public.is_3pgs_store_operator_v1(v_actor) THEN
    RAISE EXCEPTION 'Not authorised to keep the booking catalogue' USING ERRCODE = '42501';
  END IF;
  IF p_item_kind IS NULL OR p_item_kind NOT IN ('packing', 'gift')
     OR p_supply_type IS NULL OR p_supply_type NOT IN ('limited', 'replenishable') THEN
    RAISE EXCEPTION 'Choose packing or gift, and limited edition or replenishable' USING ERRCODE = '22023';
  END IF;
  v_lead := CASE WHEN p_supply_type = 'replenishable' THEN coalesce(p_lead_time_days, 6) END;
  IF v_lead NOT BETWEEN 1 AND 90 THEN
    RAISE EXCEPTION 'Lead time must be between 1 and 90 days' USING ERRCODE = '22023';
  END IF;
  SELECT sku INTO v_sku FROM public.products
   WHERE id = p_product_id AND is_active AND nullif(btrim(sku), '') IS NOT NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'Product not found' USING ERRCODE = 'P0002'; END IF;

  -- Goods receiving needs a store profile. An existing one is left as it is.
  INSERT INTO public.b2b_inventory_item_profiles (product_id, sku, item_class, primary_store_code, may_issue_to_assembly)
  VALUES (p_product_id, v_sku,
          CASE p_item_kind WHEN 'packing' THEN 'packaging_material' ELSE 'sourced_ready_product' END,
          '3PGS', p_item_kind = 'packing')
  ON CONFLICT (product_id, sku) DO NOTHING;

  INSERT INTO public.inventory_booking_catalogue (product_id, sku, item_kind, supply_type, lead_time_days, updated_by)
  VALUES (p_product_id, v_sku, p_item_kind, p_supply_type, v_lead, v_actor)
  ON CONFLICT (product_id, sku) DO UPDATE
    SET item_kind = excluded.item_kind, supply_type = excluded.supply_type,
        lead_time_days = excluded.lead_time_days, is_listed = true,
        updated_by = excluded.updated_by, updated_at = now();

  INSERT INTO public.audit_logs (actor_id, module_name, entity_name, entity_id, action_type, new_value, risk_level)
  VALUES (v_actor, 'Inventory', 'inventory_booking_catalogue', p_product_id::text, 'CATALOGUE_ITEM_SAVED',
    jsonb_build_object('sku', v_sku, 'kind', p_item_kind, 'supply', p_supply_type, 'lead_time_days', v_lead), 'normal');
END;
$$;

-- Takes an item off the catalogue. Existing bookings are not touched.
CREATE FUNCTION public.remove_3pgs_catalogue_item_v1(p_product_id uuid, p_sku text)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_actor uuid := auth.uid();
BEGIN
  IF NOT public.is_3pgs_store_operator_v1(v_actor) THEN
    RAISE EXCEPTION 'Not authorised to keep the booking catalogue' USING ERRCODE = '42501';
  END IF;
  UPDATE public.inventory_booking_catalogue
     SET is_listed = false, updated_by = v_actor, updated_at = now()
   WHERE product_id = p_product_id AND sku = p_sku AND is_listed;
  IF NOT FOUND THEN RETURN; END IF;
  INSERT INTO public.audit_logs (actor_id, module_name, entity_name, entity_id, action_type, new_value, risk_level)
  VALUES (v_actor, 'Inventory', 'inventory_booking_catalogue', p_product_id::text, 'CATALOGUE_ITEM_REMOVED',
    jsonb_build_object('sku', p_sku), 'normal');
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
  public.booking_3pgs_context_v1(),
  public.booking_3pgs_items_v1(),
  public.book_3pgs_stock_v1(uuid, text, numeric, text, text, date, text),
  public.list_3pgs_catalogue_candidates_v1(text),
  public.save_3pgs_catalogue_item_v1(uuid, text, text, integer),
  public.remove_3pgs_catalogue_item_v1(uuid, text),
  public.hold_3pgs_booking_v1(uuid, text),
  public.cancel_3pgs_booking_v1(uuid, text),
  public.send_3pgs_booking_v1(uuid, numeric, text),
  public.list_3pgs_bookings_v1(),
  public.confirm_3pgs_receipt_v1(uuid, numeric, text),
  public.assign_outlet_login_v1(uuid, text),
  public.list_outlet_logins_v1()
FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE ON FUNCTION
  public.booking_3pgs_context_v1(),
  public.booking_3pgs_items_v1(),
  public.book_3pgs_stock_v1(uuid, text, numeric, text, text, date, text),
  public.list_3pgs_catalogue_candidates_v1(text),
  public.save_3pgs_catalogue_item_v1(uuid, text, text, integer),
  public.remove_3pgs_catalogue_item_v1(uuid, text),
  public.hold_3pgs_booking_v1(uuid, text),
  public.cancel_3pgs_booking_v1(uuid, text),
  public.send_3pgs_booking_v1(uuid, numeric, text),
  public.list_3pgs_bookings_v1(),
  public.confirm_3pgs_receipt_v1(uuid, numeric, text),
  public.assign_outlet_login_v1(uuid, text),
  public.list_outlet_logins_v1()
TO authenticated;
