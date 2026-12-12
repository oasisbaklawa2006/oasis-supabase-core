-- WA-18 independent order-level provider authority, forward-only.
-- CLI-generated scaffold: 20261212090108, hosted run 48955325806.
-- No historical rewrite, order transition, finance release, activation or provider deployment.
-- Promotion requires protected release approval; rollback is a traffic hold and forward correction.
BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

-- A receipt linkage is not another submission ledger. Its identity is the real
-- operational evidence row; it contains only the immutable original byte digest.
CREATE TABLE public.wa18_provider_receipt_links (
  idempotency_key text PRIMARY KEY,
  evidence_id uuid NOT NULL UNIQUE REFERENCES public.operational_scan_records(id) ON DELETE RESTRICT,
  ingest_sha256 text NOT NULL CHECK (length(ingest_sha256)=64 AND ingest_sha256 ~ '^[0-9a-f]{64}$')
);
CREATE UNIQUE INDEX wa18_provider_receipt_links_casefold_v1
  ON public.wa18_provider_receipt_links (lower(idempotency_key COLLATE "C"));
-- Nonunique: preserved historical aliases must not prevent forward replay.
CREATE INDEX wa18_provider_operational_key_casefold_v1
  ON public.operational_scan_records (lower(idempotency_key COLLATE "C"));
-- Claim-key lookup reuses ols_central_scan_submissions_casefold_idx (20261212033000);
-- a second identical index would add write cost without improving lookups.
ALTER TABLE public.wa18_provider_receipt_links ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.wa18_provider_receipt_links FROM PUBLIC,anon,authenticated,service_role;

-- Reserve a provenance marker, independently of the existing B2B carton guard.
-- Only the trusted owner of the governed RPC may insert marked evidence.
CREATE FUNCTION public.wa18_provider_guard_evidence_v1() RETURNS trigger
LANGUAGE plpgsql SECURITY INVOKER SET search_path = '' AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF (NEW.scan_source = 'WA18_CENTRAL_PROVIDER_V1'
        OR NEW.metadata->>'authority' = 'WA18_CENTRAL_PROVIDER_V1')
       AND (current_user <> 'ob_wa18_provider_writer_v1'
         OR NEW.scan_source IS DISTINCT FROM 'WA18_CENTRAL_PROVIDER_V1'
         OR NEW.metadata->>'authority' IS DISTINCT FROM 'WA18_CENTRAL_PROVIDER_V1'
         OR NEW.entity_type IS DISTINCT FROM 'order'
         OR NEW.entity_id IS DISTINCT FROM NEW.order_id) THEN
      RAISE EXCEPTION 'WA18_PROVIDER_EVIDENCE_WRITE_DENIED' USING ERRCODE='42501';
    END IF;
    RETURN NEW;
  END IF;
  IF OLD.scan_source = 'WA18_CENTRAL_PROVIDER_V1'
     OR OLD.metadata->>'authority' = 'WA18_CENTRAL_PROVIDER_V1'
     OR (TG_OP='UPDATE' AND (NEW.scan_source='WA18_CENTRAL_PROVIDER_V1'
       OR NEW.metadata->>'authority'='WA18_CENTRAL_PROVIDER_V1')) THEN
    RAISE EXCEPTION 'WA18_PROVIDER_EVIDENCE_IMMUTABLE' USING ERRCODE='42501';
  END IF;
  IF TG_OP='DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.wa18_provider_guard_evidence_v1() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER wa18_provider_guard_evidence_v1
  BEFORE INSERT OR UPDATE OR DELETE ON public.operational_scan_records
  FOR EACH ROW EXECUTE FUNCTION public.wa18_provider_guard_evidence_v1();

CREATE FUNCTION public.wa18_provider_guard_link_v1() RETURNS trigger
LANGUAGE plpgsql SECURITY INVOKER SET search_path = '' AS $$
BEGIN
  RAISE EXCEPTION 'WA18_PROVIDER_LINK_IMMUTABLE' USING ERRCODE='42501';
END $$;
REVOKE ALL ON FUNCTION public.wa18_provider_guard_link_v1() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER wa18_provider_guard_link_v1
  BEFORE UPDATE OR DELETE OR TRUNCATE ON public.wa18_provider_receipt_links
  FOR EACH STATEMENT EXECUTE FUNCTION public.wa18_provider_guard_link_v1();


-- Separate NOLOGIN insert-only capability, modeled on the existing B2B writer.
-- This role is never granted to an API caller.
CREATE ROLE ob_wa18_provider_writer_v1 NOLOGIN NOINHERIT;
GRANT USAGE ON SCHEMA public TO ob_wa18_provider_writer_v1;
GRANT INSERT ON TABLE public.operational_scan_records TO ob_wa18_provider_writer_v1;
CREATE POLICY wa18_provider_writer_v1_insert
  ON public.operational_scan_records FOR INSERT TO ob_wa18_provider_writer_v1
  WITH CHECK (scan_source='WA18_CENTRAL_PROVIDER_V1'
    AND metadata->>'authority'='WA18_CENTRAL_PROVIDER_V1'
    AND entity_type='order' AND entity_id=order_id
    AND scan_type IN ('dispatch_gate','carton'));

CREATE FUNCTION public.wa18_provider_insert_v1(
  p_actor uuid,p_actor_role text,p_key text,p_payload jsonb,p_history uuid,p_order uuid
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE v_id uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.operational_scan_records(id,scan_type,verification_type,entity_type,entity_id,order_id,
    barcode_value,expected_barcode,verification_status,scan_source,actor_id,actor_role,correlation_id,idempotency_key,metadata)
  VALUES(v_id,p_payload->>'scan_type',p_payload->>'verification_type','order',p_order,p_order,
    p_payload->>'barcode_value',p_payload->>'expected_barcode','verified','WA18_CENTRAL_PROVIDER_V1',
    p_actor,p_actor_role,'wa18-provider:'||p_key,p_key,jsonb_build_object('authority','WA18_CENTRAL_PROVIDER_V1',
    'scan_history_id',p_history,'original_scan_source',p_payload->>'scan_source'));
  RETURN v_id;
END $$;
REVOKE ALL ON FUNCTION public.wa18_provider_insert_v1(uuid,text,text,jsonb,uuid,uuid)
  FROM PUBLIC,anon,authenticated,service_role;
GRANT CREATE ON SCHEMA public TO ob_wa18_provider_writer_v1;
GRANT ob_wa18_provider_writer_v1 TO postgres WITH SET TRUE, INHERIT FALSE;
ALTER FUNCTION public.wa18_provider_insert_v1(uuid,text,text,jsonb,uuid,uuid)
  OWNER TO ob_wa18_provider_writer_v1;
SET ROLE ob_wa18_provider_writer_v1;
GRANT EXECUTE ON FUNCTION public.wa18_provider_insert_v1(uuid,text,text,jsonb,uuid,uuid) TO postgres;
RESET ROLE;
REVOKE ob_wa18_provider_writer_v1 FROM postgres;
REVOKE CREATE ON SCHEMA public FROM ob_wa18_provider_writer_v1;

-- Serialize only the WA-18 key namespace across provider and legacy inserts.
-- Legacy records are not rewritten or adopted. Once a provider link exists,
-- another row with the same case-folded identity cannot be inserted.
CREATE FUNCTION public.wa18_provider_guard_key_v1() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
  IF TG_OP='UPDATE' AND NEW.idempotency_key IS NOT DISTINCT FROM OLD.idempotency_key THEN
    RETURN NEW;
  END IF;
  IF starts_with(lower(NEW.idempotency_key COLLATE "C"),'barcode_app|dispatch_gate|')
     OR starts_with(lower(NEW.idempotency_key COLLATE "C"),'barcode_app|carton|') THEN
    -- A fixed-snapshot caller could miss a newly committed link after waiting.
    IF current_setting('transaction_isolation') <> 'read committed' THEN
      RAISE EXCEPTION 'WA18_PROVIDER_READ_COMMITTED_REQUIRED' USING ERRCODE='40001';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('wa18-provider-key:'||lower(NEW.idempotency_key COLLATE "C"),0));
    IF EXISTS (SELECT 1 FROM public.wa18_provider_receipt_links l
       WHERE lower(l.idempotency_key COLLATE "C")=lower(NEW.idempotency_key COLLATE "C")) THEN
      RAISE EXCEPTION 'WA18_PROVIDER_KEY_ALREADY_COMMITTED' USING ERRCODE='23505';
    END IF;
  END IF;
  RETURN NEW;
END $$;
ALTER FUNCTION public.wa18_provider_guard_key_v1() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.wa18_provider_guard_key_v1() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER wa18_provider_guard_key_v1 BEFORE INSERT OR UPDATE OF idempotency_key ON public.operational_scan_records
  FOR EACH ROW EXECUTE FUNCTION public.wa18_provider_guard_key_v1();

-- Return exclusively from actual persisted evidence, never the transport claim.
CREATE FUNCTION public.wa18_provider_readback_v1(p_key text) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT CASE WHEN current_setting('role',true)='service_role' THEN coalesce(
    (SELECT jsonb_build_object('kind','committed','receipt',jsonb_build_object(
      'idempotency_key',l.idempotency_key,'central_reference',e.id::text,
      'submitted_at',to_char(e.created_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
      'ingest_sha256',l.ingest_sha256))
     FROM public.wa18_provider_receipt_links l JOIN public.operational_scan_records e ON e.id=l.evidence_id
     WHERE l.idempotency_key=p_key AND e.idempotency_key=l.idempotency_key
       AND e.scan_source='WA18_CENTRAL_PROVIDER_V1' AND e.metadata->>'authority'='WA18_CENTRAL_PROVIDER_V1'
       AND e.entity_type='order' AND e.entity_id=e.order_id AND isfinite(e.created_at)),
     jsonb_build_object('kind','missing')) ELSE jsonb_build_object('kind','denied') END
$$;
ALTER FUNCTION public.wa18_provider_readback_v1(text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.wa18_provider_readback_v1(text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.wa18_provider_readback_v1(text) TO service_role;

-- Commit one real order-level observation plus its receipt link in one transaction.
-- This prototype uses short, conservative SHARE locks on role membership tables
-- to exclude role-priority phantoms. Contention/lock-order review is mandatory
-- before promotion. Other authority rows are locked individually.
CREATE FUNCTION public.wa18_provider_commit_v1(p_key text,p_payload jsonb,p_ingest_sha256 text,p_raw text)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  c public.ols_central_scan_submissions%ROWTYPE;
  h public.ols_scan_history%ROWTYPE;
  o public.orders%ROWTYPE;
  v_id uuid;
  v_role text;
  v_type text;
  v_history_payload jsonb;
  v_receipt jsonb;
  v_gate boolean;
  v_key text;
BEGIN
  IF current_setting('role',true) IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'WA18_PROVIDER_CALLER_DENIED' USING ERRCODE='42501';
  END IF;
  IF p_key IS NULL OR length(p_key) NOT BETWEEN 8 AND 512
     OR p_ingest_sha256 IS NULL OR length(p_ingest_sha256)<>64
     OR p_ingest_sha256 !~ '^[0-9a-f]{64}$'
     OR jsonb_typeof(p_payload) IS DISTINCT FROM 'object'
     OR p_raw IS NULL OR octet_length(p_raw)>65536
     OR encode(extensions.digest(convert_to(p_raw,'UTF8'),'sha256'),'hex') IS DISTINCT FROM p_ingest_sha256
     OR p_raw::jsonb IS DISTINCT FROM jsonb_build_object('idempotency_key',p_key,'payload',p_payload) THEN
    RAISE EXCEPTION 'WA18_PROVIDER_INVALID_ENVELOPE' USING ERRCODE='22023';
  END IF;
  IF current_setting('transaction_isolation') <> 'read committed' THEN
    RAISE EXCEPTION 'WA18_PROVIDER_READ_COMMITTED_REQUIRED' USING ERRCODE='40001';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('wa18:'||p_key,0));
  SELECT * INTO c FROM public.ols_central_scan_submissions WHERE idempotency_key=p_key FOR UPDATE;
  IF NOT FOUND OR c.created_by IS NULL OR c.operator_session_id IS NULL OR c.scan_history_id IS NULL THEN
    RAISE EXCEPTION 'WA18_PROVIDER_CLAIM_REQUIRED' USING ERRCODE='42501';
  END IF;
  IF c.payload IS DISTINCT FROM p_payload THEN
    RAISE EXCEPTION 'WA18_PROVIDER_PAYLOAD_CONFLICT' USING ERRCODE='23505';
  END IF;

  v_type := p_payload->>'scan_type';
  v_key := 'barcode_app|'||v_type||'|'||(p_payload->>'barcode_value')||'|'||(p_payload->>'order_id');
  IF v_key IS DISTINCT FROM p_key OR v_type IS NULL OR v_type NOT IN ('dispatch_gate','carton')
     OR p_payload->>'source_app' IS DISTINCT FROM 'barcode_app'
     OR p_payload->>'verification_status' IS DISTINCT FROM 'verified'
     OR p_payload->>'entity_type' IS DISTINCT FROM 'order'
     OR p_payload->>'verification_type' IS DISTINCT FROM
       (CASE v_type WHEN 'dispatch_gate' THEN 'gate_check' ELSE 'identity_match' END)
     OR p_payload->>'scan_source' IS DISTINCT FROM
       (CASE v_type WHEN 'dispatch_gate' THEN 'barcode_app_gate_scan' ELSE 'barcode_app_carton_scan' END)
     OR (p_payload ? 'contract_version' AND p_payload->>'contract_version' IS DISTINCT FROM '1.0')
     OR p_payload - ARRAY['contract_version','source_app','order_id','order_number',
       'scan_type','verification_type','entity_type','barcode_value','expected_barcode','verification_status','scan_source'] <> '{}'::jsonb
     THEN RAISE EXCEPTION 'WA18_PROVIDER_INVALID_ENVELOPE' USING ERRCODE='22023'; END IF;

  -- Match staff provisioning's users-before-membership lock order. Lock the
  -- actor first, so a provisioning transaction cannot hold the actor while
  -- waiting for a membership-table lock held by this provider.
  PERFORM 1 FROM public.users WHERE id=c.created_by FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'WA18_PROVIDER_ACTOR_SESSION_DENIED' USING ERRCODE='42501';
  END IF;
  LOCK TABLE public.profiles,public.user_role_map,public.roles IN SHARE MODE;
  PERFORM 1 FROM auth.sessions WHERE id=c.operator_session_id AND user_id=c.created_by FOR SHARE;
  IF NOT FOUND OR NOT coalesce(public.trace_scan_session_active_v1(c.created_by,c.operator_session_id),false)
    OR NOT EXISTS (SELECT 1 FROM auth.sessions WHERE id=c.operator_session_id AND user_id=c.created_by
      AND (not_after IS NULL OR not_after>clock_timestamp()))
    OR NOT coalesce(public.is_internal_staff(c.created_by),false)
    OR NOT EXISTS (SELECT 1 FROM public.users WHERE id=c.created_by AND is_active IS TRUE)
    THEN RAISE EXCEPTION 'WA18_PROVIDER_ACTOR_SESSION_DENIED' USING ERRCODE='42501'; END IF;
  v_role := upper(coalesce(public.get_user_role(c.created_by),''));
  v_gate := v_role IN ('SECURITY_CONTROL','GATE_SECURITY','ADMIN','SUPER_ADMIN','OWNER')
    AND (
      EXISTS (SELECT 1 FROM public.user_role_map m JOIN public.roles r ON r.id=m.role_id
        WHERE m.user_id=c.created_by AND upper(r.role_key)=v_role AND coalesce(r.is_active,true))
      OR (NOT EXISTS (SELECT 1 FROM public.user_role_map m WHERE m.user_id=c.created_by)
        AND EXISTS (SELECT 1 FROM public.users u WHERE u.id=c.created_by AND upper(u.role)=v_role))
    );
  -- Parity with trace_scan_assert_actor_v1 as of 20261212050100. It is SECURITY
  -- INVOKER and denies this definer owner; canonical parity tests are required.
  IF NOT (v_gate OR (v_type='carton' AND EXISTS (
    SELECT 1 FROM (
      SELECT upper(u.role) AS role_key FROM public.users u WHERE u.id=c.created_by
      UNION SELECT upper(p.role) FROM public.profiles p WHERE p.id=c.created_by
      UNION SELECT upper(r.role_key) FROM public.user_role_map m
        JOIN public.roles r ON r.id=m.role_id WHERE m.user_id=c.created_by AND coalesce(r.is_active,true)
    ) membership WHERE role_key IN ('DISPATCH','DISPATCH_HEAD','DISPATCH_MANAGER',
      'DISPATCH_INCHARGE','OPERATIONS_MANAGER','ADMIN','SUPER_ADMIN','OWNER')
  ))) THEN RAISE EXCEPTION 'WA18_PROVIDER_ROLE_DENIED' USING ERRCODE='42501'; END IF;

  SELECT * INTO h FROM public.ols_scan_history WHERE id=c.scan_history_id FOR SHARE;
  IF NOT FOUND OR c.scan_history_id IS DISTINCT FROM public.trace_scan_history_id_v1(p_key)
    THEN RAISE EXCEPTION 'WA18_PROVIDER_HISTORY_DENIED' USING ERRCODE='42501'; END IF;
  v_history_payload := h.metadata->'central_payload';
  IF jsonb_typeof(v_history_payload)='object' AND v_history_payload ? 'order_id' THEN
    v_history_payload := jsonb_set(v_history_payload,'{order_id}',to_jsonb(lower(btrim(v_history_payload->>'order_id'))));
  END IF;
  IF h.user_id IS DISTINCT FROM c.created_by OR h.result IS DISTINCT FROM 'green'
    OR h.scan_value IS DISTINCT FROM p_payload->>'barcode_value'
    OR h.scan_context IS DISTINCT FROM (CASE v_type WHEN 'dispatch_gate' THEN 'gate_ctn_so' ELSE 'carton_identity' END)
    OR h.metadata->>'central_idempotency_key' IS DISTINCT FROM p_key
    OR v_history_payload IS DISTINCT FROM p_payload THEN
    RAISE EXCEPTION 'WA18_PROVIDER_HISTORY_DENIED' USING ERRCODE='42501';
  END IF;

  -- Serialize with any legacy insert in this case-folded key namespace.
  PERFORM pg_advisory_xact_lock(hashtextextended('wa18-provider-key:'||lower(p_key COLLATE "C"),0));
  -- Existing committed evidence is not rewritten on retries. A missing link is
  -- never reconstructed from a previously submitted Core claim.
  v_receipt := public.wa18_provider_readback_v1(p_key);
  IF v_receipt->>'kind'='committed' THEN
    IF NOT EXISTS (SELECT 1 FROM public.wa18_provider_receipt_links l JOIN public.operational_scan_records e ON e.id=l.evidence_id
      WHERE l.idempotency_key=p_key AND e.actor_id=c.created_by AND e.metadata->>'scan_history_id'=c.scan_history_id::text) THEN
      RAISE EXCEPTION 'WA18_PROVIDER_RECEIPT_AUTHORITY_MISMATCH' USING ERRCODE='42501';
    END IF;
    IF v_receipt->'receipt'->>'ingest_sha256' IS DISTINCT FROM p_ingest_sha256 THEN
      RAISE EXCEPTION 'WA18_PROVIDER_DIGEST_CONFLICT' USING ERRCODE='23505';
    END IF;
    RETURN v_receipt;
  END IF;
  IF c.status IS DISTINCT FROM 'ready_to_submit' OR c.readback_state IS DISTINCT FROM 'unverified'
    OR EXISTS (SELECT 1 FROM public.wa18_provider_receipt_links WHERE idempotency_key=p_key)
    OR EXISTS (SELECT 1 FROM public.operational_scan_records WHERE lower(idempotency_key COLLATE "C")=lower(p_key COLLATE "C"))
    OR EXISTS (SELECT 1 FROM public.ols_central_scan_submissions
      WHERE lower(idempotency_key COLLATE "C")=lower(p_key COLLATE "C") AND idempotency_key<>p_key) THEN
    RAISE EXCEPTION 'WA18_PROVIDER_LEGACY_RECONCILIATION_REQUIRED' USING ERRCODE='23505';
  END IF;


  SELECT * INTO o FROM public.orders WHERE id=(p_payload->>'order_id')::uuid FOR SHARE;
  IF NOT FOUND OR o.order_number IS NULL OR o.order_number !~ '^SO-[0-9]{4}-[0-9]{4,6}$'
    OR p_payload->>'order_id' IS DISTINCT FROM o.id::text
    OR p_payload->>'order_number' IS DISTINCT FROM o.order_number
    OR p_payload->>'barcode_value' IS DISTINCT FROM 'CTN-'||o.order_number
    OR p_payload->>'expected_barcode' IS DISTINCT FROM 'CTN-'||o.order_number
    OR o.status IS NULL OR lower(o.status) IN ('cancelled','canceled','rejected')
    OR (v_type='dispatch_gate' AND o.status<>'cleared_for_dispatch') THEN
    RAISE EXCEPTION 'WA18_PROVIDER_ORDER_NOT_ELIGIBLE' USING ERRCODE='55000';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM auth.sessions WHERE id=c.operator_session_id AND user_id=c.created_by
    AND (not_after IS NULL OR not_after>clock_timestamp())) THEN
    RAISE EXCEPTION 'WA18_PROVIDER_ACTOR_SESSION_DENIED' USING ERRCODE='42501';
  END IF;
  v_id := public.wa18_provider_insert_v1(c.created_by,v_role,p_key,p_payload,c.scan_history_id,o.id);
  INSERT INTO public.wa18_provider_receipt_links(idempotency_key,evidence_id,ingest_sha256)
    VALUES(p_key,v_id,p_ingest_sha256);
  v_receipt := public.wa18_provider_readback_v1(p_key);
  IF v_receipt->>'kind' IS DISTINCT FROM 'committed' THEN
    RAISE EXCEPTION 'WA18_PROVIDER_COMMITTED_EVIDENCE_UNREADABLE' USING ERRCODE='XX000';
  END IF;
  RETURN v_receipt;
END $$;
ALTER FUNCTION public.wa18_provider_commit_v1(text,jsonb,text,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.wa18_provider_commit_v1(text,jsonb,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.wa18_provider_commit_v1(text,jsonb,text,text) TO service_role;
COMMIT;
