-- Close NULL-authority bypass: NULL NOT IN (...) is unknown, so unscoped INSERTs could still allocate SO numbers.

CREATE OR REPLACE FUNCTION public.assign_order_number_on_insert()
RETURNS trigger
LANGUAGE plpgsql
SET search_path=pg_catalog,public,auth
AS $$
DECLARE
  v_authority text;
  v_jwt_role text:=nullif(current_setting('request.jwt.claim.role',true),'');
  v_jwt_sub text:=nullif(current_setting('request.jwt.claim.sub',true),'');
BEGIN
  SELECT s.authority INTO v_authority
  FROM public.sales_order_creation_scopes s
  WHERE s.backend_pid=pg_backend_pid()
    AND s.transaction_id=txid_current();

  IF NEW.order_number IS NOT NULL AND btrim(NEW.order_number)<>'' THEN
    IF session_user='postgres'
       AND current_user='postgres'
       AND auth.uid() IS NULL
       AND v_jwt_role IS NULL
       AND v_jwt_sub IS NULL
       AND v_authority IS NULL THEN
      RETURN NEW;
    END IF;
    RAISE EXCEPTION 'SO_NUMBER_SERVER_ASSIGNED' USING ERRCODE='42501';
  END IF;

  IF v_authority IS NULL OR v_authority NOT IN ('CUSTOMER_CHECKOUT','WHATSAPP_DRAFT_PROMOTION','ADMIN_PARSER_DRAFT') THEN
    RAISE EXCEPTION 'SALES_ORDER_CREATION_RPC_REQUIRED' USING ERRCODE='42501';
  END IF;

  NEW.order_number:=public.allocate_commercial_document_number_v1('SO');
  RETURN NEW;
END;
$$;

revoke all on function public.assign_order_number_on_insert() from public, anon, authenticated, service_role;