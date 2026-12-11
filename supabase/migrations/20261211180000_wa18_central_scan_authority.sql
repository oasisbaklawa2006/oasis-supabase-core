-- WA-18 Core-owned scan submission ledger. Forward-only, branch candidate.
-- No browser, anon or authenticated role may read or write the ledger/RPCs.
BEGIN;
ALTER TABLE public.ols_central_scan_submissions
  ADD COLUMN IF NOT EXISTS operator_session_id uuid,
  ADD COLUMN IF NOT EXISTS readback_state text NOT NULL DEFAULT 'unverified',
  ADD COLUMN IF NOT EXISTS readback_confirmed_at timestamptz;

ALTER TABLE public.ols_central_scan_submissions
  DROP CONSTRAINT IF EXISTS ols_central_scan_readback_state_check;
ALTER TABLE public.ols_central_scan_submissions
  ADD CONSTRAINT ols_central_scan_readback_state_check
  CHECK (readback_state IN ('unverified','confirmed','rejected')) NOT VALID;

-- New/changed submissions must have independently checked Central readback evidence.
-- NOT VALID retains historic data pending controlled remediation.
ALTER TABLE public.ols_central_scan_submissions
  DROP CONSTRAINT IF EXISTS ols_central_scan_confirmed_receipt_check;
ALTER TABLE public.ols_central_scan_submissions
  ADD CONSTRAINT ols_central_scan_confirmed_receipt_check CHECK (
    status <> 'submitted' OR (
      readback_state = 'confirmed' AND readback_confirmed_at IS NOT NULL
      AND submitted_at IS NOT NULL
      AND nullif(btrim(replace(central_reference, chr(160), ' ')), '') IS NOT NULL
      AND replace(central_reference, chr(160), ' ') !~ '^[[:space:]]|[[:space:]]
      AND replace(central_reference, chr(160), ' ') !~*
        '^[[:space:]]*(dry[[:space:]_-]*run|mock|fake|synthetic|test[[:space:]_-]*receipt|preview|central-[0-9]+)([[:space:]_-]|$)'
    )
  ) NOT VALID;

-- Keep ledger role grants deliberately narrow.
ALTER TABLE public.ols_central_scan_submissions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ols_central_scan_submissions FROM PUBLIC, anon, authenticated;
REVOKE DELETE, TRUNCATE, REFERENCES, TRIGGER ON public.ols_central_scan_submissions FROM service_role;
GRANT SELECT, INSERT, UPDATE ON public.ols_central_scan_submissions TO service_role;

-- Narrow auth-schema lookup for recovery; never grants auth.sessions table access.
-- No caller-supplied identity is accepted at the Edge boundary.
CREATE OR REPLACE FUNCTION public.trace_scan_session_recovery_allowed_v1(
  p_operator_id uuid, p_old_session_id uuid, p_new_session_id uuid
) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $
  SELECT current_setting('role', true) = 'service_role'
    AND p_old_session_id IS NOT NULL
    AND p_new_session_id IS NOT NULL
    AND p_old_session_id <> p_new_session_id
    AND EXISTS (
      SELECT 1 FROM auth.sessions s
      WHERE s.id = p_new_session_id AND s.user_id = p_operator_id
        AND (s.not_after IS NULL OR s.not_after > now())
    )
    AND NOT EXISTS (
      SELECT 1 FROM auth.sessions s
      WHERE s.id = p_old_session_id
        AND (s.not_after IS NULL OR s.not_after > now())
    )
$;
REVOKE ALL ON FUNCTION public.trace_scan_session_recovery_allowed_v1(uuid,uuid,uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.trace_scan_session_recovery_allowed_v1(uuid,uuid,uuid) TO service_role;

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
  v_existing public.ols_central_scan_submissions%ROWTYPE;
  v_history_owner uuid;
BEGIN
  IF current_user <> 'service_role' THEN
    RAISE EXCEPTION 'SERVICE_AUTHORITY_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_operator_id IS NULL OR p_session_id IS NULL OR length(v_key) NOT BETWEEN 8 AND 512
     OR jsonb_typeof(p_payload) IS DISTINCT FROM 'object'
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

  IF p_payload ? 'order_id' AND p_payload->>'order_id' <> ''
     AND p_payload->>'order_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
  THEN RAISE EXCEPTION 'INVALID_CENTRAL_ORDER_ID' USING ERRCODE = '22023'; END IF;
  v_expected := 'barcode_app|' || v_scan_type || '|' || v_barcode ||
      CASE WHEN coalesce(p_payload->>'order_id','') <> '' THEN '|' || (p_payload->>'order_id') ELSE '' END;
  IF v_key <> v_expected THEN
    RAISE EXCEPTION 'IDEMPOTENCY_KEY_MISMATCH' USING ERRCODE = '22023';
  END IF;

  IF p_scan_history_id IS NOT NULL THEN
    SELECT user_id INTO v_history_owner FROM public.ols_scan_history
     WHERE id = p_scan_history_id;
    IF NOT FOUND OR v_history_owner IS DISTINCT FROM p_operator_id THEN
      RAISE EXCEPTION 'SCAN_HISTORY_OWNER_MISMATCH' USING ERRCODE = '42501';
    END IF;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('wa18:'||v_key,0));
  SELECT * INTO v_existing FROM public.ols_central_scan_submissions
   WHERE idempotency_key = v_key FOR UPDATE;
  IF FOUND THEN
    IF v_existing.created_by IS DISTINCT FROM p_operator_id THEN
      RAISE EXCEPTION 'SCAN_OPERATOR_SESSION_CONFLICT' USING ERRCODE = '42501';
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
    -- Only an identical claim by the same operator may recover a revoked or expired session.
    -- The row lock serializes this rebind. Old-session confirm/readback then fail closed.
    IF v_existing.operator_session_id IS DISTINCT FROM p_session_id THEN
      UPDATE public.ols_central_scan_submissions SET operator_session_id = p_session_id
       WHERE idempotency_key = v_key;
    END IF;
    RETURN jsonb_build_object('status',v_existing.status,
      'readback_state',v_existing.readback_state,'duplicate',true,
      'idempotency_key',v_key);
  END IF;
  INSERT INTO public.ols_central_scan_submissions
    (idempotency_key,payload,scan_history_id,created_by,operator_session_id,status,readback_state)
  VALUES(v_key,p_payload,p_scan_history_id,p_operator_id,p_session_id,'ready_to_submit','unverified');
  RETURN jsonb_build_object('status','ready_to_submit','readback_state','unverified',
    'duplicate',false,'idempotency_key',v_key);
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
  IF v_ref = '' OR length(v_ref) > 255 OR p_central_submitted_at IS NULL
     OR replace(v_ref, chr(160), ' ') ~ '^[[:space:]]|[[:space:]]
     OR v_ref ~* '^(dry[[:space:]_-]*run|mock|fake|synthetic|test[[:space:]_-]*receipt|preview|central-[0-9]+)([[:space:]_-]|$)' THEN
    RAISE EXCEPTION 'UNVERIFIED_CENTRAL_RECEIPT' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v FROM public.ols_central_scan_submissions
    WHERE idempotency_key = btrim(p_idempotency_key) FOR UPDATE;
  IF NOT FOUND OR v.created_by IS DISTINCT FROM p_operator_id
     OR v.operator_session_id IS DISTINCT FROM p_session_id THEN
    RAISE EXCEPTION 'SCAN_OPERATOR_SESSION_CONFLICT' USING ERRCODE = '42501';
  END IF;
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
  SELECT * INTO v FROM public.ols_central_scan_submissions
    WHERE idempotency_key = btrim(p_idempotency_key);
  IF NOT FOUND OR v.created_by IS DISTINCT FROM p_operator_id
     OR v.operator_session_id IS DISTINCT FROM p_session_id THEN
    RAISE EXCEPTION 'SCAN_OPERATOR_SESSION_CONFLICT' USING ERRCODE = '42501';
  END IF;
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

     OR v_ref ~* '^(dry[[:space:]_-]*run|mock|fake|synthetic|test[[:space:]_-]*receipt|preview|central-[0-9]+)([[:space:]_-]|$)' THEN
    RAISE EXCEPTION 'UNVERIFIED_CENTRAL_RECEIPT' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v FROM public.ols_central_scan_submissions
    WHERE idempotency_key = btrim(p_idempotency_key) FOR UPDATE;
  IF NOT FOUND OR v.created_by IS DISTINCT FROM p_operator_id
     OR v.operator_session_id IS DISTINCT FROM p_session_id THEN
    RAISE EXCEPTION 'SCAN_OPERATOR_SESSION_CONFLICT' USING ERRCODE = '42501';
  END IF;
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
  SELECT * INTO v FROM public.ols_central_scan_submissions
    WHERE idempotency_key = btrim(p_idempotency_key);
  IF NOT FOUND OR v.created_by IS DISTINCT FROM p_operator_id
     OR v.operator_session_id IS DISTINCT FROM p_session_id THEN
    RAISE EXCEPTION 'SCAN_OPERATOR_SESSION_CONFLICT' USING ERRCODE = '42501';
  END IF;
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

      AND replace(central_reference, chr(160), ' ') !~*
        '^[[:space:]]*(dry[[:space:]_-]*run|mock|fake|synthetic|test[[:space:]_-]*receipt|preview|central-[0-9]+)([[:space:]_-]|$)'
    )
  ) NOT VALID;

-- Keep ledger role grants deliberately narrow.
ALTER TABLE public.ols_central_scan_submissions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ols_central_scan_submissions FROM PUBLIC, anon, authenticated;
REVOKE DELETE, TRUNCATE, REFERENCES, TRIGGER ON public.ols_central_scan_submissions FROM service_role;
GRANT SELECT, INSERT, UPDATE ON public.ols_central_scan_submissions TO service_role;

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
  v_existing public.ols_central_scan_submissions%ROWTYPE;
  v_history_owner uuid;
BEGIN
  IF current_user <> 'service_role' THEN
    RAISE EXCEPTION 'SERVICE_AUTHORITY_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_operator_id IS NULL OR p_session_id IS NULL OR length(v_key) NOT BETWEEN 8 AND 512
     OR jsonb_typeof(p_payload) IS DISTINCT FROM 'object'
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

  IF p_payload ? 'order_id' AND p_payload->>'order_id' <> ''
     AND p_payload->>'order_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
  THEN RAISE EXCEPTION 'INVALID_CENTRAL_ORDER_ID' USING ERRCODE = '22023'; END IF;
  v_expected := 'barcode_app|' || v_scan_type || '|' || v_barcode ||
      CASE WHEN coalesce(p_payload->>'order_id','') <> '' THEN '|' || (p_payload->>'order_id') ELSE '' END;
  IF v_key <> v_expected THEN
    RAISE EXCEPTION 'IDEMPOTENCY_KEY_MISMATCH' USING ERRCODE = '22023';
  END IF;

  IF p_scan_history_id IS NOT NULL THEN
    SELECT user_id INTO v_history_owner FROM public.ols_scan_history
     WHERE id = p_scan_history_id;
    IF NOT FOUND OR v_history_owner IS DISTINCT FROM p_operator_id THEN
      RAISE EXCEPTION 'SCAN_HISTORY_OWNER_MISMATCH' USING ERRCODE = '42501';
    END IF;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('wa18:'||v_key,0));
  SELECT * INTO v_existing FROM public.ols_central_scan_submissions
   WHERE idempotency_key = v_key FOR UPDATE;
  IF FOUND THEN
    IF v_existing.created_by IS DISTINCT FROM p_operator_id
       OR v_existing.operator_session_id IS DISTINCT FROM p_session_id THEN
      RAISE EXCEPTION 'SCAN_OPERATOR_SESSION_CONFLICT' USING ERRCODE = '42501';
    END IF;
    IF v_existing.payload IS DISTINCT FROM p_payload
       OR v_existing.scan_history_id IS DISTINCT FROM p_scan_history_id THEN
      RAISE EXCEPTION 'IDEMPOTENCY_PAYLOAD_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN jsonb_build_object('status',v_existing.status,
      'readback_state',v_existing.readback_state,'duplicate',true,
      'idempotency_key',v_key);
  END IF;
  INSERT INTO public.ols_central_scan_submissions
    (idempotency_key,payload,scan_history_id,created_by,operator_session_id,status,readback_state)
  VALUES(v_key,p_payload,p_scan_history_id,p_operator_id,p_session_id,'ready_to_submit','unverified');
  RETURN jsonb_build_object('status','ready_to_submit','readback_state','unverified',
    'duplicate',false,'idempotency_key',v_key);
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
  IF v_ref = '' OR length(v_ref) > 255 OR p_central_submitted_at IS NULL
     OR replace(v_ref, chr(160), ' ') ~ '^[[:space:]]|[[:space:]]
     OR v_ref ~* '^(dry[[:space:]_-]*run|mock|fake|synthetic|test[[:space:]_-]*receipt|preview|central-[0-9]+)([[:space:]_-]|$)' THEN
    RAISE EXCEPTION 'UNVERIFIED_CENTRAL_RECEIPT' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v FROM public.ols_central_scan_submissions
    WHERE idempotency_key = btrim(p_idempotency_key) FOR UPDATE;
  IF NOT FOUND OR v.created_by IS DISTINCT FROM p_operator_id
     OR v.operator_session_id IS DISTINCT FROM p_session_id THEN
    RAISE EXCEPTION 'SCAN_OPERATOR_SESSION_CONFLICT' USING ERRCODE = '42501';
  END IF;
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
  SELECT * INTO v FROM public.ols_central_scan_submissions
    WHERE idempotency_key = btrim(p_idempotency_key);
  IF NOT FOUND OR v.created_by IS DISTINCT FROM p_operator_id
     OR v.operator_session_id IS DISTINCT FROM p_session_id THEN
    RAISE EXCEPTION 'SCAN_OPERATOR_SESSION_CONFLICT' USING ERRCODE = '42501';
  END IF;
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

     OR v_ref ~* '^(dry[[:space:]_-]*run|mock|fake|synthetic|test[[:space:]_-]*receipt|preview|central-[0-9]+)([[:space:]_-]|$)' THEN
    RAISE EXCEPTION 'UNVERIFIED_CENTRAL_RECEIPT' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v FROM public.ols_central_scan_submissions
    WHERE idempotency_key = btrim(p_idempotency_key) FOR UPDATE;
  IF NOT FOUND OR v.created_by IS DISTINCT FROM p_operator_id
     OR v.operator_session_id IS DISTINCT FROM p_session_id THEN
    RAISE EXCEPTION 'SCAN_OPERATOR_SESSION_CONFLICT' USING ERRCODE = '42501';
  END IF;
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
  SELECT * INTO v FROM public.ols_central_scan_submissions
    WHERE idempotency_key = btrim(p_idempotency_key);
  IF NOT FOUND OR v.created_by IS DISTINCT FROM p_operator_id
     OR v.operator_session_id IS DISTINCT FROM p_session_id THEN
    RAISE EXCEPTION 'SCAN_OPERATOR_SESSION_CONFLICT' USING ERRCODE = '42501';
  END IF;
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
