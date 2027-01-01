-- Gate scan and gate clear belong to Security. Both required the Trace
-- 'dispatch' action, so security roles could not clear at the gate. The 'gate'
-- action is SECURITY_CONTROL, GATE_SECURITY, ADMIN, SUPER_ADMIN and OWNER.
-- Bodies are unchanged from 20260921110000 apart from that one line each.

CREATE OR REPLACE FUNCTION public.trace_record_gate_scan_v1(
  p_qr_ref text,
  p_shipping_label_id uuid,
  p_result text,
  p_reason text,
  p_idempotency_key text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_result text := lower(btrim(coalesce(p_result, '')));
  v_fingerprint text := md5(jsonb_build_array(
    p_qr_ref, p_shipping_label_id, v_result, p_reason
  )::text);
  v_prior record;
  v_scan public.ols_gate_scans;
  v_response jsonb;
BEGIN
  PERFORM public.trace_assert_role_v1('gate');
  IF nullif(btrim(p_idempotency_key), '') IS NULL
     OR nullif(btrim(p_qr_ref), '') IS NULL
     OR v_result NOT IN ('green', 'red') THEN
    RAISE EXCEPTION 'TRACE_GATE_SCAN_INVALID' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(p_idempotency_key, 0));
  SELECT payload_fingerprint, response
    INTO v_prior
    FROM public.ols_trace_mutation_receipts
   WHERE idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF v_prior.payload_fingerprint <> v_fingerprint THEN
      RAISE EXCEPTION 'IDEMPOTENCY_KEY_CONFLICT' USING ERRCODE = 'P0001';
    END IF;
    RETURN v_prior.response;
  END IF;

  INSERT INTO public.ols_gate_scans(
    qr_ref, shipping_label_id, result, reason, scanned_by
  ) VALUES(
    btrim(p_qr_ref), p_shipping_label_id, v_result,
    nullif(btrim(coalesce(p_reason, '')), ''), auth.uid()
  )
  RETURNING * INTO v_scan;

  INSERT INTO public.ols_scan_history(
    scan_value, scan_context, user_id, result, metadata
  ) VALUES(
    btrim(p_qr_ref), 'gate_shipping_qr', auth.uid(), v_result,
    jsonb_build_object(
      'reason', nullif(btrim(coalesce(p_reason, '')), ''),
      'legacy_flow', true
    )
  );

  IF v_result = 'red' AND p_shipping_label_id IS NOT NULL THEN
    INSERT INTO public.ols_audit_logs(
      action, entity_type, entity_id, user_id, details, idempotency_key
    ) VALUES(
      'gate_hold', 'shipping_label', p_shipping_label_id, auth.uid(),
      jsonb_build_object('qr_ref', btrim(p_qr_ref), 'reason', p_reason),
      p_idempotency_key || ':audit'
    );
  END IF;

  v_response := to_jsonb(v_scan);
  INSERT INTO public.ols_trace_mutation_receipts(
    idempotency_key, operation, payload_fingerprint, response, actor_id
  ) VALUES(
    p_idempotency_key, 'record_gate_scan', v_fingerprint, v_response, auth.uid()
  );

  RETURN v_response;
END
$$;

CREATE OR REPLACE FUNCTION public.trace_legacy_gate_clear_v1(
  p_qr_ref text,
  p_shipping_label_id uuid,
  p_carton_id uuid,
  p_idempotency_key text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_fingerprint text := md5(jsonb_build_array(
    p_qr_ref, p_shipping_label_id, p_carton_id
  )::text);
  v_prior record;
  v_label public.ols_shipping_labels;
  v_carton public.ols_cartons;
  v_pi public.ols_finance_pi;
  v_response jsonb;
  v_already_dispatched boolean := false;
BEGIN
  PERFORM public.trace_assert_role_v1('gate');
  IF nullif(btrim(p_idempotency_key), '') IS NULL
     OR nullif(btrim(p_qr_ref), '') IS NULL THEN
    RAISE EXCEPTION 'TRACE_GATE_CLEAR_INVALID' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(p_idempotency_key, 0));
  SELECT payload_fingerprint, response
    INTO v_prior
    FROM public.ols_trace_mutation_receipts
   WHERE idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF v_prior.payload_fingerprint <> v_fingerprint THEN
      RAISE EXCEPTION 'IDEMPOTENCY_KEY_CONFLICT' USING ERRCODE = 'P0001';
    END IF;
    RETURN v_prior.response;
  END IF;

  SELECT * INTO v_label
    FROM public.ols_shipping_labels
   WHERE id = p_shipping_label_id
   FOR UPDATE;
  SELECT * INTO v_carton
    FROM public.ols_cartons
   WHERE id = p_carton_id
   FOR UPDATE;

  IF v_label.id IS NULL OR v_carton.id IS NULL
     OR v_label.carton_id IS DISTINCT FROM v_carton.id
     OR v_label.qr_ref IS DISTINCT FROM btrim(p_qr_ref) THEN
    RAISE EXCEPTION 'TRACE_GATE_BINDING_MISMATCH' USING ERRCODE = 'P0001';
  END IF;

  SELECT * INTO v_pi
    FROM public.ols_finance_pi
   WHERE id = v_label.pi_id;
  IF v_pi.id IS NULL
     OR v_pi.status <> 'cleared'
     OR nullif(btrim(coalesce(v_pi.invoice_ref, '')), '') IS NULL THEN
    RAISE EXCEPTION 'TRACE_GATE_FINANCE_CLEARANCE_REQUIRED' USING ERRCODE = 'P0001';
  END IF;

  IF v_label.status = 'dispatched' OR v_carton.status = 'dispatched' THEN
    IF v_label.status <> 'dispatched' OR v_carton.status <> 'dispatched' THEN
      RAISE EXCEPTION 'TRACE_GATE_PARTIAL_DISPATCH_STATE' USING ERRCODE = 'P0001';
    END IF;
    v_already_dispatched := true;
  ELSE
    IF v_label.status <> 'generated'
       OR v_carton.status <> 'shipping_labelled' THEN
      RAISE EXCEPTION 'TRACE_GATE_STATE_INVALID' USING ERRCODE = 'P0001';
    END IF;

    UPDATE public.ols_cartons
       SET status = 'dispatched', updated_at = now()
     WHERE id = v_carton.id
    RETURNING * INTO v_carton;

    UPDATE public.ols_shipping_labels
       SET status = 'dispatched'
     WHERE id = v_label.id
    RETURNING * INTO v_label;

    INSERT INTO public.ols_inventory_movements(
      production_label_id, from_location, to_location, movement_type,
      reference_no, user_id
    ) VALUES(
      NULL, 'shipping', 'dispatched', 'gate_clear',
      v_carton.carton_no, auth.uid()
    );
  END IF;

  v_response := jsonb_build_object(
    'carton', to_jsonb(v_carton),
    'shipping_label', to_jsonb(v_label),
    'already_dispatched', v_already_dispatched
  );

  INSERT INTO public.ols_audit_logs(
    action, entity_type, entity_id, user_id, details, idempotency_key
  ) VALUES(
    'trace_gate_dispatched', 'shipping_label', v_label.id, auth.uid(),
    jsonb_build_object(
      'carton_id', v_carton.id,
      'qr_ref', btrim(p_qr_ref),
      'pi_id', v_pi.id
    ),
    p_idempotency_key
  );

  INSERT INTO public.ols_trace_mutation_receipts(
    idempotency_key, operation, payload_fingerprint, response, actor_id
  ) VALUES(
    p_idempotency_key, 'legacy_gate_clear', v_fingerprint, v_response, auth.uid()
  );

  RETURN v_response;
END
$$;

REVOKE ALL ON FUNCTION public.trace_record_gate_scan_v1(text,uuid,text,text,text)
  FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.trace_legacy_gate_clear_v1(text,uuid,uuid,text)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.trace_record_gate_scan_v1(text,uuid,text,text,text)
  TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.trace_legacy_gate_clear_v1(text,uuid,uuid,text)
  TO authenticated, service_role;
