-- A governed B2B job is made in kg and received by RGS in whole primary packs, but the order line is
-- in the buyer's unit. Completion compared the two directly: with 0.5 kg packs, 10 packs (5 kg) marked
-- a 10 kg line COMPLETE; with 1.5 kg packs a full 6 kg line could never complete. Accepted packs are
-- now converted back into the line's unit using the conversion frozen on the reservation.
CREATE OR REPLACE FUNCTION public.complete_order_item_from_production_v1(p_order_item_id uuid, p_correlation_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
DECLARE
  v_corr text := btrim(coalesce(p_correlation_id, ''));
  v_item public.order_items%rowtype;
  v_prior public.order_item_production_completions%rowtype;
  v_last public.order_item_production_completions%rowtype;
  v_same_product int;
  v_jobs int;
  v_job_ids uuid[];
  v_transfer_ids uuid[];
  v_accepted numeric;
  v_pack numeric;
  v_outcome text;
  v_expected_status text;
  v_expected_qty integer;
  v_role text;
  v_evidence jsonb;
BEGIN
  -- Lock the live identity before authorization so concurrent role revocation
  -- cannot leave a permitted in-flight completion after deactivation/role change.
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'ORDER_ITEM_COMPLETION_STAFF_INACTIVE' USING ERRCODE = '42501';
  END IF;
  PERFORM 1 FROM public.users u
    WHERE u.id = auth.uid() AND u.is_active IS TRUE
    FOR NO KEY UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'ORDER_ITEM_COMPLETION_STAFF_INACTIVE' USING ERRCODE = '42501';
  END IF;
  PERFORM public.assert_order_transition_role('mark_packed_ready');
  IF p_order_item_id IS NULL OR v_corr = '' THEN
    RAISE EXCEPTION 'ORDER_ITEM_COMPLETION_INVALID: order item and correlation id are required' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_item FROM public.order_items WHERE id = p_order_item_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'ORDER_ITEM_NOT_FOUND' USING ERRCODE = 'P0002'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('order-item-production:' || p_order_item_id::text, 0));

  SELECT * INTO v_prior FROM public.order_item_production_completions WHERE correlation_id = v_corr;
  IF FOUND THEN
    IF v_prior.order_item_id IS DISTINCT FROM p_order_item_id THEN
      RAISE EXCEPTION 'ORDER_ITEM_COMPLETION_CORRELATION_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN jsonb_build_object('ok', true, 'order_item_id', p_order_item_id, 'packed_qty', v_prior.packed_qty,
                              'outcome', v_prior.outcome, 'already_recorded', true);
  END IF;

  IF coalesce(v_item.department, '') = '3PCS' THEN
    RAISE EXCEPTION 'ORDER_ITEM_USE_3PGS_COMPLETION: 3PCS items complete through complete_3pgs_order_item' USING ERRCODE = '55000';
  END IF;
  IF v_item.order_id IS NULL OR v_item.product_id IS NULL OR coalesce(v_item.quantity, 0) <= 0 THEN
    RAISE EXCEPTION 'ORDER_ITEM_NOT_COMPLETABLE' USING ERRCODE = '55000';
  END IF;
  IF v_item.quantity <> trunc(v_item.quantity) THEN
    RAISE EXCEPTION 'ORDER_ITEM_QUANTITY_NOT_INTEGRAL: actual_packed_qty is an integer column' USING ERRCODE = '55000';
  END IF;

  -- Bind evidence to this order line: jobs carry order_item_id; legacy jobs without it bind by order + product only
  -- when this is the only line of that product on the order (otherwise attribution would be ambiguous).
  SELECT count(*) INTO v_same_product FROM public.order_items o
   WHERE o.order_id = v_item.order_id AND o.product_id = v_item.product_id;
  SELECT array_agg(j.id), count(*) INTO v_job_ids, v_jobs
    FROM public.production_jobs j
   WHERE j.status IN ('completed', 'transferred')
     AND (j.order_item_id = v_item.id
          OR (j.order_item_id IS NULL AND j.order_id = v_item.order_id AND j.product_id = v_item.product_id AND v_same_product = 1))
     AND (j.order_id IS NULL OR j.order_id = v_item.order_id)
     AND (j.product_id IS NULL OR j.product_id = v_item.product_id);
  IF coalesce(v_jobs, 0) = 0 THEN
    RAISE EXCEPTION 'ORDER_ITEM_NO_PRODUCTION_EVIDENCE: no completed production job is bound to this order line' USING ERRCODE = '55000';
  END IF;
  SELECT round(coalesce(sum(coalesce(t.accepted_qty * (
      SELECT (r.order_conversion_v1->>'primary_pack_net_weight_kg')::numeric
             * (r.order_conversion_v1->>'commercial_quantity')::numeric
             / nullif((r.order_conversion_v1->>'manufacturing_quantity_kg')::numeric
                      - (r.order_conversion_v1->>'rounding_variance_kg')::numeric, 0)
        FROM public.production_jobs j
        JOIN public.inventory_reservations r ON r.id = j.reservation_id
       WHERE j.id = t.job_id AND r.order_conversion_v1->>'conversion_status' = 'CONFIRMED'
    ), t.accepted_qty)), 0), 6), array_agg(t.id) INTO v_accepted, v_transfer_ids
    FROM public.production_rgs_transfers t
   WHERE t.job_id = ANY (v_job_ids) AND t.status IN ('accepted', 'partially_accepted')
     AND (t.product_id IS NULL OR t.product_id = v_item.product_id)
     AND t.accepted_qty IS NOT NULL AND t.accepted_qty > 0
     AND t.accepted_qty <= t.received_qty AND t.rejected_qty >= 0 AND t.hold_qty >= 0
     -- Unbinned canonical RGS accept writers (20260817/20260907) credit
     -- positive accepted_qty directly to AVAILABLE stock. The RGS transfer
     -- (including accepted_by/accepted_at) is RPC-governed; staff cannot
     -- UPDATE it. For BINNED receipts require the protected lot position
     -- and the matching modern/legacy receipt provenance below.
     -- Staff-insertable inventory_movements NEVER establish unbinned authority.
     AND t.accepted_by IS NOT NULL AND t.accepted_at IS NOT NULL
     AND (
       t.destination_bin_id IS NULL
       OR EXISTS (
       SELECT 1 FROM public.inventory_movements im
        WHERE im.movement_type = 'production_receipt_accepted'
          AND im.source_document_type = 'production_rgs_transfer'
          AND im.source_document_reference = t.id::text
          AND im.product_id IS NOT DISTINCT FROM t.product_id
          AND im.sku IS NOT DISTINCT FROM t.sku
          AND im.destination_location IS NOT DISTINCT FROM t.destination_store_code
          AND im.quantity = t.accepted_qty
          AND im.metadata->>'transfer_id' = t.id::text
          AND (
            im.metadata->>'inventory_bucket' = 'available'
            -- Older governed RGS receipts credited accepted stock directly to
            -- available inventory without an inventory_bucket metadata tag.
            -- Earlier governed writers posted the accepted quantity into
            -- available stock without inventory_bucket metadata. Unbinned
            -- receipts predate lot positions; binned receipts (20260907144005)
            -- must additionally prove an AVAILABLE lot was actually posted.
            OR (
              NOT (im.metadata ? 'inventory_bucket')
              AND im.reason_code = 'rgs_production_acceptance'
              AND im.metadata @> jsonb_build_object('accepted_qty', t.accepted_qty)
              AND (
                t.destination_bin_id IS NULL
                OR EXISTS (
                  SELECT 1 FROM public.inventory_lot_positions lp
                   WHERE lp.production_rgs_transfer_id = t.id
                     AND lp.product_id = t.product_id
                     AND lp.sku = t.sku
                     AND lp.location_code = t.destination_store_code
                     AND lp.bin_id = t.destination_bin_id
                     -- Depleted is a legitimate result of subsequent use;
                     -- held, rejected or expired lot positions never count.
                     AND lp.position_status IN ('available', 'depleted')
                     AND lp.storage_class NOT IN ('quarantine', 'damaged', 'rejected', 'return_to_vendor', 'expired')
                     AND (lp.expiry_date IS NULL OR lp.expiry_date >= current_date)
                     AND EXISTS (
                       SELECT 1 FROM public.inventory_movements lm
                        WHERE lm.movement_type = 'lot_position_posted'
                          AND lm.product_id = t.product_id
                          AND lm.sku = t.sku
                          AND lm.destination_location = t.destination_store_code
                          AND lm.metadata->>'production_rgs_transfer_id' = t.id::text
                          AND lm.metadata->>'bin_id' = t.destination_bin_id::text
                          AND lm.metadata->>'position_status' = 'available'
                          -- Staff may insert arbitrary JSON on the legacy movement
                          -- table. Typed containment avoids a user-crafted
                          -- nonnumeric value aborting an otherwise valid RPC.
                          AND lm.metadata @> jsonb_build_object(
                            'accepted_qty', t.accepted_qty,
                            'hold_qty', t.hold_qty
                          )
                          AND lm.quantity = t.accepted_qty + t.hold_qty
                     )
                )
              )
            )
          )
       )
     )
     -- A lot accepted earlier may have expired or its bin may now be unsafe.
     -- Fail closed on current expiry and current storage-class restrictions.
     AND (t.expiry_date IS NULL OR t.expiry_date >= current_date)
     AND (t.destination_bin_id IS NULL OR EXISTS (
       SELECT 1 FROM public.b2b_inventory_bins b
        WHERE b.id = t.destination_bin_id
          AND b.store_code = t.destination_store_code
          AND b.storage_class NOT IN ('quarantine', 'damaged', 'rejected', 'return_to_vendor', 'expired')
     ))
     -- Staff may INSERT inventory_movements under a legacy policy, so an
     -- 'available' movement alone is not authoritative for BINNED receipts.
     -- Require the transfer-linked lot-position row, which authenticated staff
     -- cannot INSERT or UPDATE, to independently confirm a usable lot state.
     AND (t.destination_bin_id IS NULL OR EXISTS (
       SELECT 1 FROM public.inventory_lot_positions lp
        WHERE lp.production_rgs_transfer_id = t.id
          AND lp.product_id = t.product_id
          AND lp.sku = t.sku
          AND lp.location_code = t.destination_store_code
          AND lp.bin_id = t.destination_bin_id
          AND lp.position_status IN ('available', 'depleted')
          AND lp.storage_class NOT IN ('quarantine', 'damaged', 'rejected', 'return_to_vendor', 'expired')
          AND (lp.expiry_date IS NULL OR lp.expiry_date >= current_date)
     ));
  IF v_accepted <= 0 THEN
    RAISE EXCEPTION 'ORDER_ITEM_NO_ACCEPTED_STOCK: production is not yet accepted by RGS receiving (QC/stock control)' USING ERRCODE = '55000';
  END IF;

  -- Order packed quantities are integer units; numeric casts round upward.
  v_pack := least(v_item.quantity, trunc(v_accepted));
  IF v_pack <= 0 THEN
    RAISE EXCEPTION 'ORDER_ITEM_NO_PACKABLE_WHOLE_UNITS' USING ERRCODE = '55000';
  END IF;
  v_outcome := CASE WHEN v_pack >= v_item.quantity THEN 'COMPLETE' ELSE 'PARTIAL' END;
  v_expected_status := CASE WHEN v_outcome = 'COMPLETE' THEN 'completed' ELSE 'partial_ready' END;
  v_expected_qty := v_pack::integer;
  SELECT * INTO v_last FROM public.order_item_production_completions
   WHERE order_item_id = p_order_item_id ORDER BY packed_qty DESC, created_at DESC, id DESC LIMIT 1;
  IF FOUND THEN
    -- A live quantity change would invalidate the immutable completion facts.
    -- Fail closed even if a privileged maintenance path bypassed the guard.
    IF v_item.quantity IS DISTINCT FROM v_last.ordered_qty THEN
      RAISE EXCEPTION 'ORDER_ITEM_COMPLETION_QUANTITY_DRIFT' USING ERRCODE = '55000';
    END IF;
    IF v_pack < v_last.packed_qty THEN
      RAISE EXCEPTION 'ORDER_ITEM_COMPLETION_ACCEPTANCE_REGRESSED' USING ERRCODE = '55000';
    END IF;
    IF v_pack = v_last.packed_qty AND v_outcome = v_last.outcome THEN
      -- If a legacy direct update damaged the packed state, restore it from
      -- current accepted evidence instead of reporting a stale no-op.
      IF v_item.actual_packed_qty IS DISTINCT FROM v_expected_qty
         OR v_item.production_status IS DISTINCT FROM v_expected_status THEN
        UPDATE public.order_items
           SET production_status = v_expected_status,
               actual_packed_qty = v_expected_qty
         WHERE id = v_item.id;
        INSERT INTO public.audit_logs(action_type,module_name,entity_name,entity_id,actor_id,risk_level,new_value)
        VALUES ('ORDER_ITEM_PRODUCTION_STATE_RESTORED','Operations','order_items',v_item.id::text,
                auth.uid(),'high',jsonb_build_object('completion_event_id',v_last.id,
                 'accepted_packed_qty',v_pack,'correlation_id',v_corr));
        RETURN jsonb_build_object('ok',true,'order_item_id',p_order_item_id,'packed_qty',v_pack,
                                  'outcome',v_outcome,'already_current',true,'row_repaired',true);
      END IF;
      RETURN jsonb_build_object('ok',true,'order_item_id',p_order_item_id,'packed_qty',v_pack,
                                'outcome',v_outcome,'already_current',true);
    END IF;
  END IF;

  v_role := upper(coalesce(public.get_user_role(auth.uid()), ''));
  v_evidence := jsonb_build_object(
    'job_ids', to_jsonb(v_job_ids), 'transfer_ids', to_jsonb(v_transfer_ids),
    'accepted_qty_total', v_accepted, 'ordered_qty', v_item.quantity, 'derived_packed_qty', v_pack);
  INSERT INTO public.order_item_production_completions(
    order_item_id, order_id, product_id, ordered_qty, packed_qty, outcome, evidence, actor_id, actor_role, correlation_id
  ) VALUES (
    v_item.id, v_item.order_id, v_item.product_id, v_item.quantity, v_pack, v_outcome, v_evidence, auth.uid(), v_role, v_corr);
  UPDATE public.order_items
     SET production_status = CASE WHEN v_outcome = 'COMPLETE' THEN 'completed' ELSE 'partial_ready' END,
         actual_packed_qty = v_pack::integer
   WHERE id = v_item.id;
  INSERT INTO public.audit_logs(action_type, module_name, entity_name, entity_id, actor_id, risk_level, new_value)
  VALUES (CASE WHEN v_outcome = 'COMPLETE' THEN 'ORDER_ITEM_PRODUCTION_COMPLETED' ELSE 'ORDER_ITEM_PRODUCTION_PARTIAL' END,
          'Operations', 'order_items', v_item.id::text, auth.uid(), 'high', v_evidence);
  RETURN jsonb_build_object('ok', true, 'order_item_id', v_item.id, 'packed_qty', v_pack, 'outcome', v_outcome,
                            'already_recorded', false, 'evidence', v_evidence);
END;
$function$;


-- Grants unchanged: signed-in staff only; the function checks the role itself.
REVOKE ALL ON FUNCTION public.complete_order_item_from_production_v1(uuid, text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.complete_order_item_from_production_v1(uuid, text) TO authenticated;
