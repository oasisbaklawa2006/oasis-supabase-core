-- 3PGS authority hardening (P1 findings from the Production 3PGS mutator audit, 2026-12-15).
--
-- 1. can_manage_b2b_inventory / can_receive_b2b_inventory / can_access_b2b_inventory_store now require an
--    ACTIVE user (u.is_active IS TRUE). A deactivated user in an allowed role used to keep inventory
--    authority for as long as a session token stayed valid. These predicates also back RLS policies, so
--    the tightening applies uniformly to every consumer.
-- 2. can_access_b2b_inventory_store: the explicit-assignment branch now requires the assignee to be active
--    internal staff (public.is_internal_staff), so an assignment row can no longer elevate a non-staff user.
-- 3. complete_3pgs_order_item: replaces the any-staff gate with an explicit active-role gate:
--    SUPER_ADMIN, ADMIN, OPERATIONS_MANAGER, PRODUCTION_MANAGER, PACKING_SUPERVISOR, STORE_3RD_PARTY.
-- 4. book_3pgs_packing_material_requisition: explicit active inventory-role gate at the top of the wrapper.
--    The role set is exactly what reserve_rgs_stock already accepts (is_inventory_manage_role OR
--    is_inventory_receive_role), so it never widens access; it only makes the gate explicit and active-aware.
-- 5. b2b_inventory_store_assignments: writes are limited to active SUPER_ADMIN / ADMIN / OPERATIONS_MANAGER,
--    and the assignee must be active internal staff (WITH CHECK). Read access is unchanged.
--
-- Not changed (intentional): is_inventory_manage_role(text) / is_inventory_receive_role(text) are IMMUTABLE
-- role-string predicates with no user argument, so they cannot test is_active. Their 3PGS callers are now
-- covered by the active-aware gates above. reserve_rgs_stock (shared with non-3PGS flows) is out of scope.
--
-- Signatures, volatility, search_path, defaults and grants are preserved; redefined SECURITY DEFINER
-- functions carry explicit REVOKE/GRANT. No data is modified.

CREATE OR REPLACE FUNCTION public.can_manage_b2b_inventory(_user_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT EXISTS (
    SELECT 1
    FROM public.users
    WHERE id = _user_id
      AND is_active IS TRUE
      AND upper(coalesce(role, '')) = ANY (
        ARRAY[
          'SUPER_ADMIN', 'ADMIN', 'OPERATIONS_MANAGER', 'PRODUCTION_MANAGER',
          'HOD_ASSEMBLY', 'STORE_INCHARGE', 'STORE_READY_GOODS', 'RGS_ADMIN',
          'INVENTORY_MANAGER', 'STORE_3RD_PARTY'
        ]
      )
  );
$function$;

REVOKE ALL ON FUNCTION public.can_manage_b2b_inventory(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.can_manage_b2b_inventory(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.can_receive_b2b_inventory(_user_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT EXISTS (
    SELECT 1
    FROM public.users
    WHERE id = _user_id
      AND is_active IS TRUE
      AND upper(coalesce(role, '')) = ANY (
        ARRAY[
          'SUPER_ADMIN', 'ADMIN', 'OPERATIONS_MANAGER', 'PRODUCTION_MANAGER',
          'STORE_INCHARGE', 'STORE_READY_GOODS', 'RGS_ADMIN', 'INVENTORY_MANAGER',
          'STORE_3RD_PARTY'
        ]
      )
  );
$function$;

REVOKE ALL ON FUNCTION public.can_receive_b2b_inventory(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.can_receive_b2b_inventory(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.can_access_b2b_inventory_store(p_user_id uuid, p_store_code text, p_required_authority text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT EXISTS (
    SELECT 1
    FROM public.users u
    WHERE u.id = p_user_id
      AND u.is_active IS TRUE
      AND upper(coalesce(u.role, '')) IN ('SUPER_ADMIN', 'ADMIN', 'OPERATIONS_MANAGER', 'INVENTORY_MANAGER')
  )
  OR EXISTS (
    SELECT 1
    FROM public.users u
    WHERE u.id = p_user_id
      AND u.is_active IS TRUE
      AND upper(coalesce(u.role, '')) = 'STORE_3RD_PARTY'
      AND upper(coalesce(p_store_code, '')) = '3PGS'
  )
  OR EXISTS (
    SELECT 1
    FROM public.b2b_inventory_store_assignments a
    WHERE a.user_id = p_user_id
      AND a.store_code = p_store_code
      AND (p_required_authority = 'receive' OR a.authority = 'manage')
      AND public.is_internal_staff(a.user_id) IS TRUE
  );
$function$;

REVOKE ALL ON FUNCTION public.can_access_b2b_inventory_store(uuid, text, text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.can_access_b2b_inventory_store(uuid, text, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.complete_3pgs_order_item(p_order_item_id uuid, p_actual_packed_qty integer DEFAULT NULL::integer)
 RETURNS order_items
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_actor_id uuid := auth.uid();
  v_item public.order_items%ROWTYPE;
  v_packed integer;
BEGIN
  IF v_actor_id IS NULL OR NOT EXISTS (
    SELECT 1
    FROM public.users u
    WHERE u.id = v_actor_id
      AND u.is_active IS TRUE
      AND upper(coalesce(u.role, '')) IN (
        'SUPER_ADMIN', 'ADMIN', 'OPERATIONS_MANAGER', 'PRODUCTION_MANAGER',
        'PACKING_SUPERVISOR', 'STORE_3RD_PARTY'
      )
  ) THEN
    RAISE EXCEPTION 'Not authorised to complete a 3PGS order item' USING ERRCODE = '42501';
  END IF;

  IF p_order_item_id IS NULL THEN
    RAISE EXCEPTION 'An order item id is required';
  END IF;

  SELECT * INTO v_item FROM public.order_items WHERE id = p_order_item_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Order item % not found', p_order_item_id;
  END IF;

  IF v_item.department IS DISTINCT FROM '3PCS' THEN
    RAISE EXCEPTION 'Order item % is not a 3PCS department item', p_order_item_id;
  END IF;

  -- Idempotent replay: a retried completion call on an already-completed item
  -- is a safe no-op, not an error.
  IF v_item.production_status = 'completed' THEN
    RETURN v_item;
  END IF;

  IF v_item.production_status IS DISTINCT FROM 'pending'
     AND v_item.production_status IS DISTINCT FROM 'in_progress'
     AND v_item.production_status IS DISTINCT FROM 'partial_ready' THEN
    RAISE EXCEPTION 'Order item % cannot be completed from status %', p_order_item_id, v_item.production_status;
  END IF;

  v_packed := coalesce(p_actual_packed_qty, v_item.quantity::integer);
  IF v_packed < 0 THEN
    RAISE EXCEPTION 'Actual packed quantity cannot be negative';
  END IF;

  UPDATE public.order_items
  SET production_status = 'completed',
      actual_packed_qty = v_packed
  WHERE id = p_order_item_id
  RETURNING * INTO v_item;

  INSERT INTO public.audit_logs (action_type, module_name, entity_name, entity_id, actor_id, risk_level)
  VALUES ('3PCS_COMPLETE', '3PCS', 'order_items', p_order_item_id::text, v_actor_id, 'normal');

  RETURN v_item;
END;
$function$;

REVOKE ALL ON FUNCTION public.complete_3pgs_order_item(uuid, integer) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.complete_3pgs_order_item(uuid, integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.book_3pgs_packing_material_requisition(p_product_id uuid, p_sku text, p_requested_qty numeric, p_requesting_department text, p_correlation_id text, p_purpose_note text DEFAULT NULL::text)
 RETURNS inventory_reservations
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_reservation public.inventory_reservations%ROWTYPE;
  -- regexp_replace(..., '\s', ...) uses POSIX character classes, unlike
  -- btrim(text) (one-argument form), which only strips the literal space
  -- character -- a tab/newline-only value would otherwise pass validation.
  v_purpose_note text := nullif(regexp_replace(coalesce(p_purpose_note, ''), '^\s+|\s+$', '', 'g'), '');
  v_pre_existing_id uuid;
BEGIN
  -- Explicit active inventory-role gate. Same role set reserve_rgs_stock accepts; never wider. The
  -- message intentionally matches reserve_rgs_stock's so the caller-visible contract is unchanged.
  IF auth.uid() IS NULL OR NOT EXISTS (
    SELECT 1
    FROM public.users u
    WHERE u.id = auth.uid()
      AND u.is_active IS TRUE
      AND (public.is_inventory_manage_role(u.role) OR public.is_inventory_receive_role(u.role))
  ) THEN
    RAISE EXCEPTION 'Not authorised to reserve RGS stock' USING ERRCODE = '42501';
  END IF;

  IF p_requesting_department IS NULL OR p_requesting_department !~ '\S' THEN
    RAISE EXCEPTION 'Requesting department is required for a 3PGS packing-material booking';
  END IF;
  -- Validated here, ahead of building reservation_number below: reserve_rgs_stock
  -- also validates this, but only after concatenation has already turned a
  -- null/blank correlation id into a null reservation_number, which would
  -- otherwise surface as a generic NOT NULL violation instead of this clear message.
  IF p_correlation_id IS NULL OR p_correlation_id !~ '\S' THEN
    RAISE EXCEPTION 'A correlation id is required';
  END IF;

  -- Recorded before calling reserve_rgs_stock (which itself returns an
  -- existing row untouched on a correlation_id replay) so the purpose-note
  -- write below can be gated on "did this call actually create the row"
  -- -- not on whether the existing row's notes happen to be NULL. Checking
  -- v_reservation.notes IS NULL instead would let a replay with a nonblank
  -- note mutate an already-existing reservation that simply had no note yet.
  SELECT id INTO v_pre_existing_id FROM public.inventory_reservations WHERE correlation_id = p_correlation_id;

  -- Delegates quantity validation to reserve_rgs_stock -- not duplicated here.
  v_reservation := public.reserve_rgs_stock(
    p_reservation_number := 'INT-3PGS:' || p_correlation_id,
    p_order_id := NULL,
    p_product_id := p_product_id,
    p_sku := p_sku,
    p_requested_qty := p_requested_qty,
    p_source_department := p_requesting_department,
    p_correlation_id := p_correlation_id,
    p_priority := 'normal',
    p_location_code := '3PGS',
    p_demand_source_type := 'internal',
    p_demand_reference := NULL
  );

  -- Record the purpose note only on the call that actually created the
  -- reservation -- never on a replay, even one that supplies a note where
  -- the original had none. Blank/whitespace notes are treated as absent.
  IF v_pre_existing_id IS NULL AND v_purpose_note IS NOT NULL THEN
    UPDATE public.inventory_reservations
    SET notes = v_purpose_note
    WHERE id = v_reservation.id
    RETURNING * INTO v_reservation;
  END IF;

  RETURN v_reservation;
END;
$function$;

REVOKE ALL ON FUNCTION public.book_3pgs_packing_material_requisition(uuid, text, numeric, text, text, text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.book_3pgs_packing_material_requisition(uuid, text, numeric, text, text, text) TO authenticated;

-- Assignment writers: active SUPER_ADMIN / ADMIN / OPERATIONS_MANAGER only.
CREATE OR REPLACE FUNCTION public.can_administer_b2b_inventory_assignments(p_user_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT EXISTS (
    SELECT 1
    FROM public.users u
    WHERE u.id = p_user_id
      AND u.is_active IS TRUE
      AND upper(coalesce(u.role, '')) IN ('SUPER_ADMIN', 'ADMIN', 'OPERATIONS_MANAGER')
  );
$function$;

REVOKE ALL ON FUNCTION public.can_administer_b2b_inventory_assignments(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.can_administer_b2b_inventory_assignments(uuid) TO authenticated;

DROP POLICY IF EXISTS "Inventory managers maintain store assignments" ON public.b2b_inventory_store_assignments;

CREATE POLICY "Assignment admins insert store assignments" ON public.b2b_inventory_store_assignments
  FOR INSERT TO authenticated
  WITH CHECK (
    public.can_administer_b2b_inventory_assignments((SELECT auth.uid()))
    AND public.is_internal_staff(user_id) IS TRUE
  );

CREATE POLICY "Assignment admins update store assignments" ON public.b2b_inventory_store_assignments
  FOR UPDATE TO authenticated
  USING (public.can_administer_b2b_inventory_assignments((SELECT auth.uid())))
  WITH CHECK (
    public.can_administer_b2b_inventory_assignments((SELECT auth.uid()))
    AND public.is_internal_staff(user_id) IS TRUE
  );

CREATE POLICY "Assignment admins delete store assignments" ON public.b2b_inventory_store_assignments
  FOR DELETE TO authenticated
  USING (public.can_administer_b2b_inventory_assignments((SELECT auth.uid())));
