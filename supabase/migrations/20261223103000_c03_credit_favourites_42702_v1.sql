-- C-03 / T10–T11: Resolve PL/pgSQL 42702 ambiguous column references in governed buyer/credit RPCs.

CREATE OR REPLACE FUNCTION public.request_credit_authority_v1(
  p_company_id uuid, p_order_id uuid, p_proforma_invoice_id uuid,
  p_commercial_version_id uuid, p_credit_type text, p_requested_amount numeric,
  p_source_channel text, p_source_reference text, p_reason text,
  p_correlation_id text, p_idempotency_key text, p_expires_at timestamptz DEFAULT NULL,
  p_actor_id uuid DEFAULT auth.uid()
) RETURNS TABLE(request_id uuid, status text, already_requested boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
#variable_conflict use_column
DECLARE v_actor uuid := coalesce(p_actor_id, auth.uid()); v_existing public.credit_authority_idempotency%rowtype;
  v_request public.credit_requests%rowtype; v_prior public.credit_requests%rowtype; v_fingerprint text; v_value numeric; v_paid numeric;
BEGIN
  IF v_actor IS NULL OR auth.uid() IS DISTINCT FROM v_actor OR NOT public.is_internal_staff(v_actor) THEN
    RAISE EXCEPTION 'CREDIT_REQUEST_ACTOR_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_credit_type NOT IN ('short_term_so','long_term_limit') OR p_requested_amount IS NULL OR p_requested_amount <= 0
     OR p_company_id IS NULL OR p_order_id IS NULL OR p_proforma_invoice_id IS NULL OR p_commercial_version_id IS NULL
     OR nullif(btrim(p_source_channel), '') IS NULL OR nullif(btrim(p_reason), '') IS NULL
     OR nullif(btrim(p_correlation_id), '') IS NULL OR nullif(btrim(p_idempotency_key), '') IS NULL THEN
    RAISE EXCEPTION 'CREDIT_REQUEST_EVIDENCE_REQUIRED' USING ERRCODE = 'P0001';
  END IF;
  v_fingerprint := md5(concat_ws('|','REQUEST',p_company_id,p_order_id,p_proforma_invoice_id,p_commercial_version_id,p_credit_type,p_requested_amount,btrim(p_source_channel),coalesce(p_source_reference,''),btrim(p_reason),coalesce(p_expires_at::text,''),btrim(p_correlation_id)));
  PERFORM pg_advisory_xact_lock(hashtextextended('credit-company:' || p_company_id::text, 0));
  SELECT * INTO v_existing FROM public.credit_authority_idempotency WHERE idempotency_key = btrim(p_idempotency_key) FOR UPDATE;
  IF FOUND THEN
    IF v_existing.actor_id IS DISTINCT FROM v_actor OR v_existing.request_fingerprint IS DISTINCT FROM v_fingerprint THEN RAISE EXCEPTION 'CREDIT_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505'; END IF;
    RETURN QUERY SELECT v_existing.request_id, (v_existing.response->>'status'), true; RETURN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.sales_order_proforma_invoices p WHERE p.id = p_proforma_invoice_id AND p.order_id = p_order_id AND p.commercial_version_id = p_commercial_version_id AND p.status IN ('READY_FOR_ISSUE','ISSUED')) THEN
    RAISE EXCEPTION 'CREDIT_PI_BINDING_MISMATCH' USING ERRCODE = '40001';
  END IF;
  SELECT (p.frozen_commercial_snapshot->>'sales_order_value')::numeric INTO v_value
    FROM public.sales_order_proforma_invoices p
   WHERE p.id = p_proforma_invoice_id AND p.order_id = p_order_id AND p.commercial_version_id = p_commercial_version_id;
  IF v_value IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.orders o
     WHERE o.id = p_order_id AND o.company_id = p_company_id
       AND o.commercial_current_version = (SELECT version_number FROM public.sales_order_commercial_versions WHERE id = p_commercial_version_id AND order_id = p_order_id)
  ) THEN RAISE EXCEPTION 'CREDIT_COMMERCIAL_BINDING_MISMATCH' USING ERRCODE = '40001'; END IF;
  IF p_credit_type = 'short_term_so' THEN
    SELECT coalesce(sum(op.verified_amount),0) INTO v_paid
      FROM public.order_payments op
     WHERE op.proforma_invoice_id = p_proforma_invoice_id AND op.status = 'verified';
    IF p_requested_amount > greatest(0, v_value - v_paid) THEN RAISE EXCEPTION 'CREDIT_REQUEST_EXCEEDS_REMAINING_SO_VALUE' USING ERRCODE = '22003'; END IF;
  END IF;
  IF nullif(btrim(p_source_reference), '') IS NOT NULL THEN
    SELECT * INTO v_prior FROM public.credit_requests cr
     WHERE cr.company_id = p_company_id AND cr.commercial_version_id = p_commercial_version_id
       AND cr.credit_type = p_credit_type AND cr.source_reference = btrim(p_source_reference)
       AND cr.status IN ('pending','approved')
     ORDER BY cr.created_at, cr.id LIMIT 1;
    IF FOUND THEN
      IF v_prior.requested_amount IS DISTINCT FROM p_requested_amount OR v_prior.order_id IS DISTINCT FROM p_order_id
         OR v_prior.proforma_invoice_id IS DISTINCT FROM p_proforma_invoice_id THEN
        RAISE EXCEPTION 'CREDIT_SOURCE_DUPLICATE_CONFLICT' USING ERRCODE = '23505';
      END IF;
      INSERT INTO public.credit_authority_idempotency(idempotency_key,operation,request_fingerprint,request_id,response,actor_id)
      VALUES (btrim(p_idempotency_key),'REQUEST',v_fingerprint,v_prior.id,jsonb_build_object('request_id',v_prior.id,'status',v_prior.status),v_actor);
      RETURN QUERY SELECT v_prior.id, v_prior.status, true; RETURN;
    END IF;
  END IF;
  INSERT INTO public.credit_requests(company_id,requested_by,credit_type,requested_amount,status,notes,order_id,proforma_invoice_id,commercial_version_id,source_channel,source_reference,actor_role,correlation_id,idempotency_key,expires_at)
  VALUES (p_company_id,v_actor,p_credit_type,p_requested_amount,'pending',btrim(p_reason),p_order_id,p_proforma_invoice_id,p_commercial_version_id,btrim(p_source_channel),nullif(btrim(p_source_reference),''),upper(public.get_user_role(v_actor)),btrim(p_correlation_id),btrim(p_idempotency_key),p_expires_at)
  RETURNING * INTO v_request;
  INSERT INTO public.credit_authority_idempotency(idempotency_key,operation,request_fingerprint,request_id,response,actor_id)
  VALUES (btrim(p_idempotency_key),'REQUEST',v_fingerprint,v_request.id,jsonb_build_object('request_id',v_request.id,'status',v_request.status),v_actor);
  RETURN QUERY SELECT v_request.id, v_request.status, false;
END;
$$;

REVOKE ALL ON FUNCTION public.request_credit_authority_v1(uuid,uuid,uuid,uuid,text,numeric,text,text,text,text,text,timestamptz,uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.request_credit_authority_v1(uuid,uuid,uuid,uuid,text,numeric,text,text,text,text,text,timestamptz,uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.set_customer_product_favourite_v1(
  p_product_id uuid,
  p_is_favourite boolean
) RETURNS TABLE(
  product_id uuid,
  is_favourite boolean
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=pg_catalog,public,auth
AS $$
#variable_conflict use_column
DECLARE
  v_uid uuid:=auth.uid();
  v_company_id uuid:=public.customer_buyer_eligible_company_id();
  v_available boolean;
BEGIN
  IF v_uid IS NULL OR v_company_id IS NULL THEN
    RAISE EXCEPTION 'FAVOURITE_BUYER_CONTEXT_REQUIRED' USING ERRCODE='42501';
  END IF;
  IF p_product_id IS NULL OR p_is_favourite IS NULL THEN
    RAISE EXCEPTION 'FAVOURITE_INPUT_REQUIRED' USING ERRCODE='22023';
  END IF;

  IF p_is_favourite THEN
    SELECT coalesce(a.is_available,false) INTO v_available
    FROM public.customer_resolve_buyer_product_authority_v1(v_company_id,p_product_id) a;
    IF NOT coalesce(v_available,false) THEN
      RAISE EXCEPTION 'FAVOURITE_PRODUCT_NOT_AVAILABLE' USING ERRCODE='P0001';
    END IF;
    INSERT INTO public.customer_product_favourites AS cpf(company_id,user_id,product_id)
    VALUES(v_company_id,v_uid,p_product_id)
    ON CONFLICT(user_id,company_id,product_id) DO NOTHING;
  ELSE
    DELETE FROM public.customer_product_favourites cpf
    WHERE cpf.company_id=v_company_id AND cpf.user_id=v_uid AND cpf.product_id=p_product_id;
  END IF;

  RETURN QUERY SELECT p_product_id,p_is_favourite;
END;
$$;

REVOKE ALL ON FUNCTION public.set_customer_product_favourite_v1(uuid,boolean)
  FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.set_customer_product_favourite_v1(uuid,boolean)
  TO authenticated;