-- ENG-02/03: Core-owned atomic CTN-SO order observation receipt.
-- Forward-only. Order-level observations never constitute B2B carton Gate proof.
-- Rollback posture: hold client activation, revoke EXECUTE on trace_submit_order_scan_v1
-- via a separately governed forward patch. Preserve immutable scan/receipt rows.
-- Existing ambiguous legacy rows are not promoted or rewritten automatically.
SET LOCAL lock_timeout='5s';
SET LOCAL statement_timeout='120s';

DO $role$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname='ob_trace_order_scan_writer_v1') THEN
    CREATE ROLE ob_trace_order_scan_writer_v1 NOLOGIN NOINHERIT;
  END IF;
END;
$role$;
GRANT USAGE ON SCHEMA public TO ob_trace_order_scan_writer_v1;
GRANT INSERT ON TABLE public.operational_scan_records TO ob_trace_order_scan_writer_v1;
CREATE POLICY "Trace order scan dedicated writer" ON public.operational_scan_records
 FOR INSERT TO ob_trace_order_scan_writer_v1 WITH CHECK (
  entity_type='order' AND entity_id=order_id
  AND scan_type IN ('carton','dispatch_gate')
  AND metadata->>'authority'='TRACE_CENTRAL_ORDER_SCAN_V1'
  AND idempotency_key LIKE 'trace_central_order_scan_v1|%'
 );

-- Reserve only the new namespace. The existing B2B Gate writer and historical
-- legacy order/carton observations retain their existing contracts.
CREATE FUNCTION public.guard_trace_order_scan_insert_v1() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,public AS $guard$
BEGIN
  IF (NEW.metadata->>'authority'='TRACE_CENTRAL_ORDER_SCAN_V1' OR
      NEW.idempotency_key LIKE 'trace_central_order_scan_v1|%') AND
      current_user<>'ob_trace_order_scan_writer_v1' THEN
    RAISE EXCEPTION 'TRACE_ORDER_SCAN_DIRECT_INSERT_FORBIDDEN' USING ERRCODE='42501';
  END IF;
  RETURN NEW;
END;
$guard$;
CREATE TRIGGER trg_trace_order_scan_authority BEFORE INSERT ON public.operational_scan_records
 FOR EACH ROW EXECUTE FUNCTION public.guard_trace_order_scan_insert_v1();
REVOKE ALL ON FUNCTION public.guard_trace_order_scan_insert_v1() FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public._insert_trace_central_order_scan_v1(
 p_type text,p_verify text,p_order uuid,p_barcode text,p_source text,
 p_actor uuid,p_actor_role text,p_record_key text
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $insert$
DECLARE v_id uuid := gen_random_uuid();
BEGIN
 INSERT INTO public.operational_scan_records(id,scan_type,verification_type,entity_type,entity_id,order_id,
 barcode_value,expected_barcode,verification_status,scan_source,actor_id,actor_role,correlation_id,idempotency_key,metadata)
 VALUES(v_id,p_type,p_verify,'order',p_order,p_order,p_barcode,p_barcode,'verified',p_source,p_actor,p_actor_role,
 'trace-order-scan:'||p_record_key,p_record_key,jsonb_build_object('authority','TRACE_CENTRAL_ORDER_SCAN_V1','contract_version','1.0'));
 RETURN v_id;
END;
$insert$;
REVOKE ALL ON FUNCTION public._insert_trace_central_order_scan_v1(text,text,uuid,text,text,uuid,text,text)
 FROM PUBLIC,anon,authenticated,service_role;
GRANT CREATE ON SCHEMA public TO ob_trace_order_scan_writer_v1;
GRANT ob_trace_order_scan_writer_v1 TO postgres WITH SET TRUE, INHERIT FALSE;
ALTER FUNCTION public._insert_trace_central_order_scan_v1(text,text,uuid,text,text,uuid,text,text)
 OWNER TO ob_trace_order_scan_writer_v1;
SET ROLE ob_trace_order_scan_writer_v1;
GRANT EXECUTE ON FUNCTION public._insert_trace_central_order_scan_v1(text,text,uuid,text,text,uuid,text,text) TO postgres;
RESET ROLE;
REVOKE ob_trace_order_scan_writer_v1 FROM postgres;
REVOKE CREATE ON SCHEMA public FROM ob_trace_order_scan_writer_v1;

-- Prevent direct API forgery of the new receipt namespace or authoritative
-- scan-history metadata. Existing non-authoritative history remains untouched.
CREATE FUNCTION public.guard_trace_central_receipt_insert_v1() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,public AS $guard$
BEGIN
 IF (NEW.operation='trace_central_order_scan_v1' OR NEW.idempotency_key LIKE 'trace_central_order_scan_v1|%')
    AND current_user<>'postgres' THEN
   RAISE EXCEPTION 'TRACE_ORDER_RECEIPT_DIRECT_INSERT_FORBIDDEN' USING ERRCODE='42501';
 END IF;
 RETURN NEW;
END;
$guard$;
CREATE TRIGGER trg_trace_central_receipt_insert BEFORE INSERT ON public.ols_trace_mutation_receipts
 FOR EACH ROW EXECUTE FUNCTION public.guard_trace_central_receipt_insert_v1();
REVOKE ALL ON FUNCTION public.guard_trace_central_receipt_insert_v1() FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.guard_trace_central_history_v1() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,public AS $guard$
BEGIN
 IF current_user<>'postgres' THEN
   IF TG_OP<>'INSERT' AND OLD.metadata->>'central_receipt_authority'='core_trace_order_scan_v1' THEN
     RAISE EXCEPTION 'TRACE_ORDER_HISTORY_MUTATION_FORBIDDEN' USING ERRCODE='42501';
   END IF;
   IF TG_OP<>'DELETE' AND NEW.metadata->>'central_receipt_authority'='core_trace_order_scan_v1' THEN
     RAISE EXCEPTION 'TRACE_ORDER_HISTORY_DIRECT_WRITE_FORBIDDEN' USING ERRCODE='42501';
   END IF;
 END IF;
 IF TG_OP='DELETE' THEN RETURN OLD; END IF;
 RETURN NEW;
END;
$guard$;
CREATE TRIGGER trg_trace_central_history BEFORE INSERT OR UPDATE OR DELETE ON public.ols_scan_history
 FOR EACH ROW EXECUTE FUNCTION public.guard_trace_central_history_v1();
REVOKE ALL ON FUNCTION public.guard_trace_central_history_v1() FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.trace_submit_order_scan_v1(
  p_idempotency_key text, p_payload jsonb, p_scan_history_id uuid DEFAULT NULL, p_expected_actor_id uuid DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
SET TimeZone = 'UTC'
AS $fn$
DECLARE
  v_actor uuid := auth.uid();
  v_order uuid;
  v_number text;
  v_order_status text;
  v_type text;
  v_verify text;
  v_source text;
  v_barcode text;
  v_key text;
  v_record_key text;
  v_scan_id uuid;
  v_hash text;
  v_history_hash bytea;
  v_history_id uuid;
  v_history public.ols_scan_history%ROWTYPE;
  v_scan public.operational_scan_records%ROWTYPE;
  v_prior public.ols_trace_mutation_receipts%ROWTYPE;
  v_reply jsonb;
  v_duplicate boolean := false;
BEGIN
  IF v_actor IS NULL OR NOT public.is_internal_staff(v_actor) OR NOT EXISTS (
    SELECT 1 FROM public.users WHERE id=v_actor AND is_active IS TRUE
  ) THEN
    RAISE EXCEPTION 'TRACE_SUBMIT_ACTOR_UNAUTHORIZED' USING ERRCODE='42501';
  END IF;
  IF p_expected_actor_id IS DISTINCT FROM v_actor THEN
    RAISE EXCEPTION 'TRACE_SUBMIT_ACTOR_MISMATCH' USING ERRCODE='42501';
  END IF;
  IF jsonb_typeof(p_payload) IS DISTINCT FROM 'object' OR
     p_payload - ARRAY['contract_version','source_app','order_id','order_number','scan_type',
     'verification_type','entity_type','barcode_value','expected_barcode',
     'verification_status','scan_source'] <> '{}'::jsonb OR
     coalesce(p_payload->>'contract_version','1.0') <> '1.0' OR
     p_payload->>'source_app' IS DISTINCT FROM 'barcode_app' OR
     p_payload->>'entity_type' IS DISTINCT FROM 'order' OR
     p_payload->>'verification_status' IS DISTINCT FROM 'verified' THEN
    RAISE EXCEPTION 'TRACE_SUBMIT_INVALID_CONTRACT' USING ERRCODE='22023';
  END IF;
  v_type := p_payload->>'scan_type';
  CASE v_type
    WHEN 'carton' THEN
      IF public.trace_role_allowed_v1('dispatch') THEN
        PERFORM public.trace_assert_role_v1('dispatch');
      ELSE
        PERFORM public.assert_order_transition_role('gate_release');
      END IF;
      v_verify := 'identity_match'; v_source := 'barcode_app_carton_scan';
    WHEN 'dispatch_gate' THEN
      PERFORM public.assert_order_transition_role('gate_release');
      v_verify := 'gate_check'; v_source := 'barcode_app_gate_scan';
    ELSE RAISE EXCEPTION 'TRACE_SUBMIT_INVALID_SCAN_TYPE' USING ERRCODE='22023';
  END CASE;
  IF p_payload->>'verification_type' IS DISTINCT FROM v_verify OR
     p_payload->>'scan_source' IS DISTINCT FROM v_source OR
     coalesce(p_payload->>'order_id','') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'TRACE_SUBMIT_INVALID_IDENTITY' USING ERRCODE='22023';
  END IF;
  v_order := (p_payload->>'order_id')::uuid;
  SELECT order_number,status INTO v_number,v_order_status FROM public.orders WHERE id=v_order FOR SHARE;
  IF NOT FOUND OR coalesce(v_number,'') !~ '^SO-[0-9]{4}-[0-9]{4,6}$' OR
     p_payload->>'order_number' IS DISTINCT FROM v_number THEN
    RAISE EXCEPTION 'TRACE_SUBMIT_ORDER_MISMATCH' USING ERRCODE='22023';
  END IF;
  v_barcode := 'CTN-' || v_number;
  v_key := 'barcode_app|' || v_type || '|' || v_barcode || '|' || v_order::text;
  IF p_payload->>'barcode_value' IS DISTINCT FROM v_barcode OR
     p_payload->>'expected_barcode' IS DISTINCT FROM v_barcode OR
     btrim(p_idempotency_key) IS DISTINCT FROM v_key THEN
    RAISE EXCEPTION 'TRACE_SUBMIT_BARCODE_OR_KEY_MISMATCH' USING ERRCODE='22023';
  END IF;
  -- Derive the same deterministic UUID as Trace; never update an arbitrary history row.
  v_record_key := 'trace_central_order_scan_v1|' || v_key;
  v_history_hash := substring(extensions.digest(convert_to('ols_scan_history:' || v_key,'UTF8'),'sha256') FROM 1 FOR 16);
  v_history_hash := set_byte(v_history_hash,6,(get_byte(v_history_hash,6) & 15) | 64);
  v_history_hash := set_byte(v_history_hash,8,(get_byte(v_history_hash,8) & 63) | 128);
  v_history_id := encode(v_history_hash,'hex')::uuid;
  IF p_scan_history_id IS NOT NULL AND p_scan_history_id <> v_history_id THEN
    RAISE EXCEPTION 'TRACE_SUBMIT_HISTORY_ID_MISMATCH' USING ERRCODE='22023';
  END IF;
  v_hash := encode(extensions.digest(convert_to(jsonb_build_array('1.0',v_type,v_order,v_number,v_barcode)::text,'UTF8'),'sha256'),'hex');
  -- Global key lock, durable unique receipt key and operational record unique key.
  PERFORM pg_advisory_xact_lock(hashtextextended(v_record_key,0));
  SELECT * INTO v_prior FROM public.ols_trace_mutation_receipts WHERE idempotency_key=v_record_key;
  IF FOUND THEN
    IF v_prior.operation <> 'trace_central_order_scan_v1' OR
       v_prior.payload_fingerprint <> v_hash OR v_prior.actor_id <> v_actor THEN
      RAISE EXCEPTION 'TRACE_SUBMIT_IDEMPOTENCY_CONFLICT' USING ERRCODE='23505';
    END IF;
    SELECT * INTO v_scan FROM public.operational_scan_records
      WHERE idempotency_key=v_record_key AND id::text=v_prior.response->>'central_reference'
        AND order_id=v_order AND entity_id=v_order AND entity_type='order'
        AND scan_type=v_type AND verification_type=v_verify
        AND barcode_value=v_barcode AND expected_barcode=v_barcode
        AND verification_status='verified' AND scan_source=v_source
        AND actor_id=v_actor AND metadata->>'authority'='TRACE_CENTRAL_ORDER_SCAN_V1';
    IF NOT FOUND THEN
      RAISE EXCEPTION 'TRACE_SUBMIT_RECEIPT_INCONSISTENT' USING ERRCODE='55000';
    END IF;
    v_reply := jsonb_build_object('ok',true,'status','submitted','central_reference',v_scan.id,
      'submitted_at',v_scan.created_at,'receipt_authority','core_trace_order_scan_v1','idempotency_key',v_key,'scan_history_id',v_history_id,'actor_id',v_actor);
    IF v_prior.response IS DISTINCT FROM v_reply THEN
      RAISE EXCEPTION 'TRACE_SUBMIT_RECEIPT_INCONSISTENT' USING ERRCODE='55000';
    END IF;
    v_duplicate := true;
  ELSIF EXISTS (SELECT 1 FROM public.operational_scan_records WHERE idempotency_key IN (v_key,v_record_key)) THEN
    -- Never adopt historical/untrusted records merely because a key exists.
    RAISE EXCEPTION 'TRACE_SUBMIT_LEGACY_RECONCILIATION_REQUIRED' USING ERRCODE='55000';
  ELSIF v_type='dispatch_gate' AND v_order_status IS DISTINCT FROM 'cleared_for_dispatch' THEN
    RAISE EXCEPTION 'TRACE_SUBMIT_ORDER_NOT_CLEARED' USING ERRCODE='55000';
  ELSIF lower(coalesce(v_order_status,'')) IN ('cancelled','canceled','rejected') THEN
    RAISE EXCEPTION 'TRACE_SUBMIT_ORDER_INACTIVE' USING ERRCODE='55000';
  END IF;
  SELECT * INTO v_history FROM public.ols_scan_history WHERE id=v_history_id FOR UPDATE;
  IF FOUND AND (v_history.user_id IS DISTINCT FROM v_actor OR
      v_history.scan_value IS DISTINCT FROM v_barcode OR
      v_history.scan_context IS DISTINCT FROM CASE v_type WHEN 'carton' THEN 'carton_identity' ELSE 'gate_ctn_so' END OR
      v_history.result IS DISTINCT FROM 'green' OR
      v_history.metadata->>'central_idempotency_key' IS DISTINCT FROM v_key) THEN
    RAISE EXCEPTION 'TRACE_SUBMIT_HISTORY_RECONCILIATION_REQUIRED' USING ERRCODE='55000';
  END IF;
  IF NOT v_duplicate THEN
    v_scan_id := public._insert_trace_central_order_scan_v1(v_type,v_verify,v_order,v_barcode,v_source,v_actor,
      public.get_user_role(v_actor)::text,v_record_key);
    SELECT * INTO STRICT v_scan FROM public.operational_scan_records WHERE id=v_scan_id;
    v_reply := jsonb_build_object('ok',true,'status','submitted','central_reference',v_scan.id,
      'submitted_at',v_scan.created_at,'receipt_authority','core_trace_order_scan_v1','idempotency_key',v_key,'scan_history_id',v_history_id,'actor_id',v_actor);
    INSERT INTO public.ols_trace_mutation_receipts(idempotency_key,operation,payload_fingerprint,response,actor_id)
      VALUES(v_record_key,'trace_central_order_scan_v1',v_hash,v_reply,v_actor);
  END IF;
  -- Preserve unrelated metadata. The evidence row, immutable receipt, and
  -- history commit or roll back together; no client-side status promotion.
  IF v_history.id IS NULL THEN
    INSERT INTO public.ols_scan_history(id,scan_value,scan_context,user_id,result,metadata)
      VALUES(v_history_id,v_barcode,CASE v_type WHEN 'carton' THEN 'carton_identity' ELSE 'gate_ctn_so' END,v_actor,'green',
        jsonb_build_object('central_idempotency_key',v_key,'central_payload',p_payload || jsonb_build_object('contract_version','1.0'),
          'central_sync_status','submitted','central_receipt_authority','core_trace_order_scan_v1','central_reference',v_reply->'central_reference',
          'central_submitted_at',v_reply->'submitted_at','central_failure_reason',null));
  ELSE
    UPDATE public.ols_scan_history SET metadata=coalesce(metadata,'{}'::jsonb) ||
      jsonb_build_object('central_payload',p_payload || jsonb_build_object('contract_version','1.0'),'central_sync_status','submitted','central_receipt_authority','core_trace_order_scan_v1','central_reference',v_reply->'central_reference',
        'central_submitted_at',v_reply->'submitted_at','central_failure_reason',null)
      WHERE id=v_history_id AND user_id=v_actor;
  END IF;
  IF v_duplicate THEN
    RETURN v_reply || jsonb_build_object('ok',false,'duplicate',true);
  END IF;
  RETURN v_reply;
END;
$fn$;
REVOKE ALL ON FUNCTION public.trace_submit_order_scan_v1(text,jsonb,uuid,uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.trace_submit_order_scan_v1(text,jsonb,uuid,uuid) TO authenticated;
