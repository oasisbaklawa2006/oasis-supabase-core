-- WA-18: consolidate #632 order authority without a parallel submission RPC.
-- Forward-only; no historical data rewrite and no B2B Gate proof creation.
BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '120s';

-- Match the canonical gate_release primary role predicate and Trace dispatch
-- membership policy; never accept roles or operator identities from payloads.
CREATE FUNCTION public.trace_scan_assert_actor_v1(p_actor uuid, p_type text)
RETURNS void LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = '' AS $$
DECLARE v_gate boolean;
BEGIN
  IF current_user <> 'service_role' OR p_actor IS NULL
     OR NOT coalesce(public.is_internal_staff(p_actor),false)
     OR NOT EXISTS (SELECT 1 FROM public.users WHERE id=p_actor AND is_active IS TRUE) THEN
    RAISE EXCEPTION 'SCAN_ACTOR_UNAUTHORIZED' USING ERRCODE='42501';
  END IF;
  v_gate := upper(coalesce(public.get_user_role(p_actor),'')) IN
    ('SECURITY_CONTROL','GATE_SECURITY','ADMIN','SUPER_ADMIN','OWNER');
  IF p_type = 'dispatch_gate' AND v_gate THEN RETURN; END IF;
  IF p_type = 'carton' AND (v_gate OR EXISTS (
    SELECT 1 FROM public.user_roles WHERE user_id=p_actor
    AND upper(role::text) IN ('DISPATCH','DISPATCH_HEAD','DISPATCH_MANAGER',
      'DISPATCH_INCHARGE','OPERATIONS_MANAGER','ADMIN','SUPER_ADMIN','OWNER')
  )) THEN RETURN; END IF;
  RAISE EXCEPTION 'SCAN_TYPE_ROLE_REQUIRED' USING ERRCODE='42501';
END $$;
REVOKE ALL ON FUNCTION public.trace_scan_assert_actor_v1(uuid,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.trace_scan_assert_actor_v1(uuid,text) TO service_role;

-- Same SHA-256 UUID algorithm as Trace's deterministicScanHistoryId.
CREATE FUNCTION public.trace_scan_history_id_v1(p_key text)
RETURNS uuid LANGUAGE sql IMMUTABLE STRICT SECURITY INVOKER SET search_path = '' AS $$
  SELECT encode(set_byte(set_byte(bytes,6,(get_byte(bytes,6)&15)|64),
    8,(get_byte(bytes,8)&63)|128),'hex')::uuid
  FROM (SELECT substring(extensions.digest(convert_to('ols_scan_history:'||p_key,'UTF8'),
    'sha256') FROM 1 FOR 16) AS bytes) hash_bytes
$$;
REVOKE ALL ON FUNCTION public.trace_scan_history_id_v1(text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.trace_scan_history_id_v1(text) TO service_role;

-- A display receipt in browser-writable metadata is never authoritative.
-- Bind the existing green observation, not arbitrary caller-owned history.
CREATE FUNCTION public.trace_scan_assert_history_v1(
  p_actor uuid,p_key text,p_payload jsonb,p_history_id uuid
) RETURNS void LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = '' AS $$
DECLARE
  v_history public.ols_scan_history%ROWTYPE;
  v_payload jsonb;
BEGIN
  IF current_user <> 'service_role' OR p_history_id IS NULL
     OR p_history_id IS DISTINCT FROM public.trace_scan_history_id_v1(p_key) THEN
    RAISE EXCEPTION 'SCAN_HISTORY_ID_MISMATCH' USING ERRCODE='42501';
  END IF;
  SELECT * INTO v_history FROM public.ols_scan_history WHERE id=p_history_id;
  v_payload := v_history.metadata->'central_payload';
  IF jsonb_typeof(v_payload) = 'object' AND v_payload ? 'order_id' THEN
    v_payload := jsonb_set(v_payload,'{order_id}',to_jsonb(lower(btrim(v_payload->>'order_id'))));
  END IF;
  IF v_history.id IS NULL OR v_history.user_id IS DISTINCT FROM p_actor
     OR v_history.scan_value IS DISTINCT FROM p_payload->>'barcode_value'
     OR v_history.scan_context IS DISTINCT FROM (CASE p_payload->>'scan_type'
       WHEN 'dispatch_gate' THEN 'gate_ctn_so' ELSE 'carton_identity' END)
     OR v_history.result IS DISTINCT FROM 'green'
     OR v_history.metadata->>'central_idempotency_key' IS DISTINCT FROM p_key
     OR v_payload IS DISTINCT FROM p_payload THEN
    RAISE EXCEPTION 'SCAN_HISTORY_EVIDENCE_MISMATCH' USING ERRCODE='42501';
  END IF;
END $$;
REVOKE ALL ON FUNCTION public.trace_scan_assert_history_v1(uuid,text,jsonb,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.trace_scan_assert_history_v1(uuid,text,jsonb,uuid) TO service_role;

-- Authoritative order identity for both observation types. Only new Gate
-- observations require the current clearance; an uncertain existing claim
-- can be reconciled by readback alone if the order has since advanced.
CREATE FUNCTION public.trace_scan_order_ingest_allowed_v1(p_payload jsonb)
RETURNS boolean LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = '' AS $$
DECLARE
  v_number text;
  v_status text;
BEGIN
  IF current_user <> 'service_role' OR p_payload->>'order_id' IS NULL THEN
    RAISE EXCEPTION 'SCAN_ORDER_ID_REQUIRED' USING ERRCODE='22023';
  END IF;
  SELECT order_number,status INTO v_number,v_status FROM public.orders
    WHERE id=(p_payload->>'order_id')::uuid;
  IF NOT FOUND OR v_number IS NULL OR v_number !~ '^SO-[0-9]{4}-[0-9]{4,6}$'
     OR p_payload->>'order_number' IS DISTINCT FROM v_number
     OR p_payload->>'barcode_value' IS DISTINCT FROM 'CTN-'||v_number
     OR p_payload->>'expected_barcode' IS DISTINCT FROM 'CTN-'||v_number THEN
    RAISE EXCEPTION 'SCAN_ORDER_IDENTITY_MISMATCH' USING ERRCODE='22023';
  END IF;
  IF v_status IS NULL OR lower(v_status) IN ('cancelled','canceled','rejected') THEN
    RETURN false;
  END IF;
  RETURN p_payload->>'scan_type' <> 'dispatch_gate' OR v_status='cleared_for_dispatch';
END $$;
REVOKE ALL ON FUNCTION public.trace_scan_order_ingest_allowed_v1(jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.trace_scan_order_ingest_allowed_v1(jsonb) TO service_role;

CREATE OR REPLACE FUNCTION public.trace_scan_claim_v1(
  p_operator_id uuid, p_session_id uuid, p_idempotency_key text,
  p_payload jsonb, p_scan_history_id uuid DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path = ''
AS $$
DECLARE
  v_key text := btrim(coalesce(p_idempotency_key,''));
  v_barcode text := upper(btrim(coalesce(p_payload->>'barcode_value','')));
  v_scan_type text := p_payload->>'scan_type';
  v_expected text;
  v_order_id text := lower(btrim(p_payload->>'order_id'));
  v_existing public.ols_central_scan_submissions%ROWTYPE;
  v_ingest_allowed boolean;
BEGIN
  IF current_user <> 'service_role' THEN
    RAISE EXCEPTION 'SERVICE_AUTHORITY_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF NOT coalesce(public.trace_scan_session_active_v1(p_operator_id,p_session_id), false) THEN
    RAISE EXCEPTION 'SCAN_OPERATOR_SESSION_CONFLICT' USING ERRCODE = '42501';
  END IF;
  IF p_operator_id IS NULL OR p_session_id IS NULL OR length(v_key) NOT BETWEEN 8 AND 512
     OR jsonb_typeof(p_payload) IS DISTINCT FROM 'object'
     OR p_payload - ARRAY['contract_version','source_app','order_id','order_number',
       'scan_type','verification_type','entity_type','barcode_value','expected_barcode',
       'verification_status','scan_source'] <> '{}'::jsonb
     OR coalesce(p_payload->>'source_app','') <> 'barcode_app'
     OR coalesce(p_payload->>'verification_status','') <> 'verified'
     OR coalesce(v_scan_type,'') NOT IN ('dispatch_gate','carton')
     OR v_barcode = '' OR length(v_barcode) > 255 OR strpos(v_barcode, '|') > 0
     OR coalesce(p_payload->>'expected_barcode','') = ''
     OR upper(btrim(p_payload->>'expected_barcode')) <> v_barcode
     OR coalesce(p_payload->>'entity_type','') <> 'order'
     OR (p_payload ? 'contract_version' AND (p_payload->>'contract_version') IS DISTINCT FROM '1.0')
     OR (v_scan_type = 'dispatch_gate' AND (
         coalesce(p_payload->>'verification_type','') <> 'gate_check'
         OR coalesce(p_payload->>'scan_source','') <> 'barcode_app_gate_scan'
         OR coalesce(p_payload->>'expected_barcode','') <> p_payload->>'barcode_value'
         OR coalesce(p_payload->>'order_id','') = ''
         OR coalesce(p_payload->>'order_number','') = ''
     ))
     OR (v_scan_type = 'carton' AND (
         coalesce(p_payload->>'verification_type','') <> 'identity_match'
         OR coalesce(p_payload->>'scan_source','') <> 'barcode_app_carton_scan'
     ))
  THEN RAISE EXCEPTION 'INVALID_VERIFIED_SCAN_ENVELOPE' USING ERRCODE = '22023'; END IF;

  IF p_payload ? 'order_id' AND (v_order_id IS NULL OR v_order_id = '' OR v_order_id !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')
  THEN RAISE EXCEPTION 'INVALID_CENTRAL_ORDER_ID' USING ERRCODE = '22023'; END IF;
  IF v_order_id IS NOT NULL THEN
    p_payload := jsonb_set(p_payload, '{order_id}', to_jsonb(v_order_id));
  END IF;
  v_expected := 'barcode_app|' || v_scan_type || '|' || v_barcode ||
      CASE WHEN v_order_id IS NOT NULL THEN '|' || v_order_id ELSE '' END;
  IF v_key <> v_expected THEN
    RAISE EXCEPTION 'IDEMPOTENCY_KEY_MISMATCH' USING ERRCODE = '22023';
  END IF;

  PERFORM public.trace_scan_assert_actor_v1(p_operator_id,v_scan_type);

  PERFORM pg_advisory_xact_lock(hashtextextended('wa18:'||v_key,0));
  -- Legacy noncanonical keys are quarantined rather than silently creating a second identity.
  IF EXISTS (SELECT 1 FROM public.ols_central_scan_submissions
    WHERE lower(idempotency_key COLLATE "C") = lower(v_key COLLATE "C")
      AND idempotency_key COLLATE "C" <> v_key COLLATE "C") THEN
    RAISE EXCEPTION 'LEGACY_SCAN_KEY_RECONCILIATION_REQUIRED' USING ERRCODE = '23505';
  END IF;
  SELECT * INTO v_existing FROM public.ols_central_scan_submissions
   WHERE idempotency_key = v_key FOR UPDATE;
  IF FOUND THEN
    IF v_existing.created_by IS DISTINCT FROM p_operator_id THEN
      RAISE EXCEPTION 'SCAN_OPERATOR_SESSION_CONFLICT' USING ERRCODE = '42501';
    END IF;
    IF v_existing.status = 'submitted' AND v_existing.readback_state IS DISTINCT FROM 'confirmed' THEN
      RAISE EXCEPTION 'LEGACY_SCAN_RECEIPT_RECONCILIATION_REQUIRED' USING ERRCODE = '23505';
    END IF;
    IF v_existing.operator_session_id IS DISTINCT FROM p_session_id
       AND NOT coalesce(public.trace_scan_session_recovery_allowed_v1(
         p_operator_id, v_existing.operator_session_id, p_session_id), false) THEN
      RAISE EXCEPTION 'SCAN_OPERATOR_SESSION_CONFLICT' USING ERRCODE = '42501';
    END IF;
    IF v_existing.payload IS DISTINCT FROM p_payload
       OR v_existing.scan_history_id IS DISTINCT FROM p_scan_history_id THEN
      RAISE EXCEPTION 'IDEMPOTENCY_PAYLOAD_CONFLICT' USING ERRCODE = '23505';
    END IF;
    PERFORM public.trace_scan_assert_history_v1(p_operator_id,v_key,p_payload,p_scan_history_id);
    v_ingest_allowed := public.trace_scan_order_ingest_allowed_v1(p_payload);
    -- Only an identical claim by the same operator may recover a revoked or expired session.
    -- The row lock serializes this rebind. Old-session confirm/readback then fail closed.
    IF v_existing.operator_session_id IS DISTINCT FROM p_session_id THEN
      UPDATE public.ols_central_scan_submissions SET operator_session_id = p_session_id
       WHERE idempotency_key = v_key;
    END IF;
    RETURN jsonb_build_object('status',v_existing.status,
      'readback_state',v_existing.readback_state,'duplicate',true,
      'idempotency_key',v_key,'ingest_allowed',v_ingest_allowed);
  END IF;
  v_ingest_allowed := public.trace_scan_order_ingest_allowed_v1(p_payload);
  IF NOT v_ingest_allowed THEN
    RAISE EXCEPTION 'SCAN_ORDER_NOT_ELIGIBLE' USING ERRCODE='55000';
  END IF;
  PERFORM public.trace_scan_assert_history_v1(p_operator_id,v_key,p_payload,p_scan_history_id);
  INSERT INTO public.ols_central_scan_submissions
    (idempotency_key,payload,scan_history_id,created_by,operator_session_id,status,readback_state)
  VALUES(v_key,p_payload,p_scan_history_id,p_operator_id,p_session_id,'ready_to_submit','unverified');
  RETURN jsonb_build_object('status','ready_to_submit','readback_state','unverified',
    'duplicate',false,'idempotency_key',v_key,'ingest_allowed',true);
END $$;

CREATE OR REPLACE FUNCTION public.trace_scan_confirm_v1(
  p_operator_id uuid, p_session_id uuid, p_idempotency_key text,
  p_central_reference text, p_central_submitted_at timestamptz
) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path = ''
AS $$
DECLARE v public.ols_central_scan_submissions%ROWTYPE; v_ref text := coalesce(p_central_reference,'');
BEGIN
  IF current_user <> 'service_role' THEN
    RAISE EXCEPTION 'SERVICE_AUTHORITY_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF NOT coalesce(public.trace_scan_session_active_v1(p_operator_id,p_session_id), false) THEN
    RAISE EXCEPTION 'SCAN_OPERATOR_SESSION_CONFLICT' USING ERRCODE = '42501';
  END IF;
  IF NOT public.trace_scan_receipt_valid_v1(v_ref)
     OR p_central_submitted_at IS NULL OR NOT isfinite(p_central_submitted_at) THEN
    RAISE EXCEPTION 'UNVERIFIED_CENTRAL_RECEIPT' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v FROM public.ols_central_scan_submissions
    WHERE idempotency_key = btrim(p_idempotency_key) FOR UPDATE;
  IF NOT FOUND OR v.created_by IS DISTINCT FROM p_operator_id
     OR v.operator_session_id IS DISTINCT FROM p_session_id THEN
    RAISE EXCEPTION 'SCAN_OPERATOR_SESSION_CONFLICT' USING ERRCODE = '42501';
  END IF;
  PERFORM public.trace_scan_assert_actor_v1(p_operator_id,v.payload->>'scan_type');
  PERFORM public.trace_scan_assert_history_v1(p_operator_id,v.idempotency_key,v.payload,v.scan_history_id);
  IF v.status = 'submitted' AND
     (v.central_reference IS DISTINCT FROM v_ref OR
      v.submitted_at IS DISTINCT FROM p_central_submitted_at) THEN
    RAISE EXCEPTION 'CENTRAL_RECEIPT_CONFLICT' USING ERRCODE = '23505';
  END IF;
  UPDATE public.ols_central_scan_submissions
     SET status = 'submitted', central_reference = v_ref,
         submitted_at = p_central_submitted_at, readback_state = 'confirmed',
         readback_confirmed_at = now(), failure_reason = NULL
   WHERE idempotency_key = btrim(p_idempotency_key);
  RETURN jsonb_build_object('status','submitted','readback_state','confirmed',
    'idempotency_key',btrim(p_idempotency_key),'central_reference',v_ref,
    'submitted_at',p_central_submitted_at);
END $$;

CREATE OR REPLACE FUNCTION public.trace_scan_readback_v1(
  p_operator_id uuid, p_session_id uuid, p_idempotency_key text
) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path = ''
AS $$
DECLARE v public.ols_central_scan_submissions%ROWTYPE;
BEGIN
  IF current_user <> 'service_role' THEN
    RAISE EXCEPTION 'SERVICE_AUTHORITY_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF NOT coalesce(public.trace_scan_session_active_v1(p_operator_id,p_session_id), false) THEN
    RAISE EXCEPTION 'SCAN_OPERATOR_SESSION_CONFLICT' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO v FROM public.ols_central_scan_submissions
    WHERE idempotency_key = btrim(p_idempotency_key);
  IF NOT FOUND OR v.created_by IS DISTINCT FROM p_operator_id
     OR v.operator_session_id IS DISTINCT FROM p_session_id THEN
    RAISE EXCEPTION 'SCAN_OPERATOR_SESSION_CONFLICT' USING ERRCODE = '42501';
  END IF;
  PERFORM public.trace_scan_assert_actor_v1(p_operator_id,v.payload->>'scan_type');
  PERFORM public.trace_scan_assert_history_v1(p_operator_id,v.idempotency_key,v.payload,v.scan_history_id);
  RETURN jsonb_build_object('status',v.status,'readback_state',v.readback_state,
    'idempotency_key',v.idempotency_key,'central_reference',v.central_reference,
    'submitted_at',v.submitted_at,'readback_confirmed_at',v.readback_confirmed_at);
END $$;

REVOKE ALL ON FUNCTION public.trace_scan_claim_v1(uuid,uuid,text,jsonb,uuid)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.trace_scan_confirm_v1(uuid,uuid,text,text,timestamptz)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.trace_scan_readback_v1(uuid,uuid,text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.trace_scan_claim_v1(uuid,uuid,text,jsonb,uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.trace_scan_confirm_v1(uuid,uuid,text,text,timestamptz) TO service_role;
GRANT EXECUTE ON FUNCTION public.trace_scan_readback_v1(uuid,uuid,text) TO service_role;
COMMIT;
