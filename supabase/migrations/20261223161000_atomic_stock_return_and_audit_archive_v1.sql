-- Three Central saves that write several tables from the browser, each as one
-- transaction: stock adjustment, return settlement, audit-log archive.
-- Nothing here changes existing rows. Central must be switched to these functions
-- separately; the direct table writes it uses today keep working until then,
-- except archiving, which the audit_logs append-only trigger already refuses.

BEGIN;

-- ---------------------------------------------------------------------------
-- 1. Stock adjustment: quantity, adjustment record and audit entry together.
-- ---------------------------------------------------------------------------
ALTER TABLE public.inventory_adjustments
  ADD COLUMN IF NOT EXISTS actor_id uuid,
  ADD COLUMN IF NOT EXISTS previous_quantity numeric,
  ADD COLUMN IF NOT EXISTS new_quantity numeric,
  ADD COLUMN IF NOT EXISTS idempotency_key uuid;

CREATE UNIQUE INDEX IF NOT EXISTS inventory_adjustments_idempotency_key_uidx
  ON public.inventory_adjustments (idempotency_key) WHERE idempotency_key IS NOT NULL;

CREATE OR REPLACE FUNCTION public.adjust_factory_stock_v1(
  p_product_id uuid,
  p_adjustment_type text,
  p_quantity numeric,
  p_idempotency_key uuid,
  p_notes text DEFAULT NULL
)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid := auth.uid();
  v_prior public.inventory_adjustments%ROWTYPE;
  v_ids uuid[];
  v_before numeric;
  v_after numeric;
  v_adjustment_id uuid;
BEGIN
  -- Same authority as the factory_inventory write policy this replaces.
  IF v_actor IS NULL OR NOT public.is_internal_staff(v_actor) THEN
    RAISE EXCEPTION 'STOCK_ADJUST_STAFF_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_product_id IS NULL OR p_idempotency_key IS NULL OR p_adjustment_type IS NULL THEN
    RAISE EXCEPTION 'STOCK_ADJUST_EVIDENCE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  -- Wastage and damage go through the governed production and inventory-exception flows.
  IF p_adjustment_type NOT IN ('excess_production', 'manual_correction') THEN
    RAISE EXCEPTION 'STOCK_ADJUST_TYPE_NOT_ALLOWED' USING ERRCODE = '22023';
  END IF;
  IF p_quantity IS NULL OR p_quantity <= 0 OR p_quantity IN ('NaN'::numeric, 'Infinity'::numeric) THEN
    RAISE EXCEPTION 'STOCK_ADJUST_QUANTITY_INVALID' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('factory-stock:' || p_product_id::text, 0));

  SELECT * INTO v_prior FROM public.inventory_adjustments WHERE idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF v_prior.product_id IS DISTINCT FROM p_product_id
       OR v_prior.adjustment_type IS DISTINCT FROM p_adjustment_type
       OR v_prior.quantity IS DISTINCT FROM p_quantity
       OR v_prior.actor_id IS DISTINCT FROM v_actor THEN
      RAISE EXCEPTION 'STOCK_ADJUST_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN jsonb_build_object(
      'adjustment_id', v_prior.id, 'product_id', p_product_id,
      'previous_quantity', v_prior.previous_quantity, 'new_quantity', v_prior.new_quantity,
      'already_applied', true);
  END IF;

  PERFORM 1 FROM public.products WHERE id = p_product_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'PRODUCT_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;

  SELECT array_agg(s.id), max(s.quantity) INTO v_ids, v_before
  FROM (
    SELECT id, coalesce(quantity, 0) AS quantity
    FROM public.factory_inventory WHERE product_id = p_product_id FOR UPDATE
  ) s;
  IF cardinality(v_ids) > 1 THEN
    RAISE EXCEPTION 'STOCK_ROWS_DUPLICATED_FOR_PRODUCT' USING ERRCODE = '55000';
  END IF;

  v_before := coalesce(v_before, 0);
  v_after := v_before + p_quantity;
  IF v_ids IS NULL THEN
    INSERT INTO public.factory_inventory (product_id, quantity, last_updated)
    VALUES (p_product_id, v_after, now());
  ELSE
    UPDATE public.factory_inventory SET quantity = v_after, last_updated = now() WHERE id = v_ids[1];
  END IF;

  INSERT INTO public.inventory_adjustments
    (product_id, adjustment_type, quantity, notes, actor_id, previous_quantity, new_quantity, idempotency_key)
  VALUES
    (p_product_id, p_adjustment_type, p_quantity,
     coalesce(nullif(btrim(p_notes), ''), 'Manual Ops adjustment'), v_actor, v_before, v_after, p_idempotency_key)
  RETURNING id INTO v_adjustment_id;

  INSERT INTO public.audit_logs (actor_id, module_name, entity_name, entity_id, action_type, old_value, new_value)
  VALUES (v_actor, 'inventory', 'factory_inventory', p_product_id::text, 'stock_adjusted',
    jsonb_build_object('quantity', v_before),
    jsonb_build_object('quantity', v_after, 'adjustment_id', v_adjustment_id, 'adjustment_type', p_adjustment_type));

  RETURN jsonb_build_object(
    'adjustment_id', v_adjustment_id, 'product_id', p_product_id,
    'previous_quantity', v_before, 'new_quantity', v_after, 'already_applied', false);
END;
$function$;

-- ---------------------------------------------------------------------------
-- 2. Return settlement: wallet credit, return record and audit entry together.
--    record_wallet_entry_v1 stays the only wallet writer and enforces the finance
--    role, step-up sign-in and commercial binding. Source channel and reference
--    match Central's current calls, so a return credited by the old path cannot
--    be credited again here.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.settle_order_return_v1(p_return_id uuid, p_credit_amount numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid := auth.uid();
  v_return public.order_returns%ROWTYPE;
  v_company uuid;
  v_original numeric;
  v_pi_ids uuid[];
  v_version_ids uuid[];
  v_source text;
  v_entry uuid;
  v_balance numeric;
BEGIN
  PERFORM public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF p_return_id IS NULL OR p_credit_amount IS NULL OR p_credit_amount <= 0
     OR p_credit_amount IN ('NaN'::numeric, 'Infinity'::numeric)
     OR p_credit_amount <> round(p_credit_amount, 2) THEN
    RAISE EXCEPTION 'RETURN_CREDIT_AMOUNT_INVALID' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_return FROM public.order_returns WHERE id = p_return_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'RETURN_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;
  v_source := 'order-return:' || p_return_id::text;

  IF v_return.status = 'credited' THEN
    IF v_return.final_credit_value IS DISTINCT FROM p_credit_amount THEN
      RAISE EXCEPTION 'RETURN_ALREADY_CREDITED_DIFFERENT_AMOUNT' USING ERRCODE = '23505';
    END IF;
    RETURN jsonb_build_object('return_id', p_return_id, 'status', 'credited',
      'credit_amount', p_credit_amount, 'already_applied', true);
  END IF;

  SELECT o.company_id INTO v_company FROM public.orders o WHERE o.id = v_return.order_id;
  IF v_company IS NULL THEN
    RAISE EXCEPTION 'RETURN_ORDER_COMPANY_REQUIRED' USING ERRCODE = '55000';
  END IF;
  SELECT array_agg(p.id), array_agg(p.commercial_version_id) INTO v_pi_ids, v_version_ids
  FROM public.sales_order_proforma_invoices p
  WHERE p.order_id = v_return.order_id AND p.status IN ('READY_FOR_ISSUE', 'ISSUED');
  IF coalesce(cardinality(v_pi_ids), 0) <> 1 THEN
    RAISE EXCEPTION 'RETURN_SINGLE_ACTIVE_PI_REQUIRED' USING ERRCODE = '55000';
  END IF;

  SELECT coalesce(p.base_price, 0) * v_return.quantity_returned INTO v_original
  FROM public.products p WHERE p.id = v_return.product_id;

  SELECT w.entry_id, w.balance INTO STRICT v_entry, v_balance
  FROM public.record_wallet_entry_v1(
    v_company, 'credit', p_credit_amount, 'INR', v_return.order_id, v_pi_ids[1], v_version_ids[1],
    'CENTRAL_FINANCE', v_source, 'Approved order return wallet credit',
    'return-settlement:' || v_source, 'return-settlement:' || v_source, v_actor) w;

  UPDATE public.order_returns
  SET original_value = coalesce(v_original, 0), final_credit_value = p_credit_amount,
      admin_approval = true, status = 'credited'
  WHERE id = p_return_id;

  INSERT INTO public.audit_logs (actor_id, module_name, entity_name, entity_id, action_type, old_value, new_value, risk_level)
  VALUES (v_actor, 'finance', 'order_returns', p_return_id::text, 'wallet_credit_executed',
    jsonb_build_object('status', v_return.status),
    jsonb_build_object('status', 'credited', 'credit_value', p_credit_amount,
      'loss_amount', greatest(coalesce(v_original, 0) - p_credit_amount, 0),
      'company_id', v_company, 'product_id', v_return.product_id,
      'wallet_entry_id', v_entry, 'resulting_wallet_balance', v_balance),
    'high');

  RETURN jsonb_build_object('return_id', p_return_id, 'status', 'credited',
    'credit_amount', p_credit_amount, 'wallet_entry_id', v_entry,
    'wallet_balance', v_balance, 'already_applied', false);
END;
$function$;

CREATE OR REPLACE FUNCTION public.settle_inward_advice_v1(
  p_advice_id uuid,
  p_settlement_value numeric,
  p_fault_attribution text,
  p_fault_department text DEFAULT NULL
)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid := auth.uid();
  v_advice public.inward_material_advice%ROWTYPE;
  v_department text := nullif(btrim(p_fault_department), '');
  v_source text;
  v_entry uuid;
  v_balance numeric;
BEGIN
  PERFORM public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF p_advice_id IS NULL OR p_settlement_value IS NULL OR p_settlement_value < 0
     OR p_settlement_value IN ('NaN'::numeric, 'Infinity'::numeric)
     OR p_settlement_value <> round(p_settlement_value, 2) THEN
    RAISE EXCEPTION 'RETURN_CREDIT_AMOUNT_INVALID' USING ERRCODE = '22023';
  END IF;
  IF p_fault_attribution IS NULL
     OR p_fault_attribution NOT IN ('Sales Error', 'Manufacturing Defect', 'Logistics Damage') THEN
    RAISE EXCEPTION 'RETURN_FAULT_INVALID' USING ERRCODE = '22023';
  END IF;
  IF p_fault_attribution <> 'Manufacturing Defect' THEN
    v_department := NULL;
  ELSIF v_department IS NULL THEN
    RAISE EXCEPTION 'RETURN_FAULT_DEPARTMENT_REQUIRED' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_advice FROM public.inward_material_advice WHERE id = p_advice_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'RETURN_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;
  v_source := 'inward-advice:' || p_advice_id::text;

  IF v_advice.status = 'settled' THEN
    IF v_advice.settlement_value IS DISTINCT FROM p_settlement_value
       OR v_advice.fault_attribution IS DISTINCT FROM p_fault_attribution
       OR v_advice.fault_department IS DISTINCT FROM v_department THEN
      RAISE EXCEPTION 'RETURN_ALREADY_SETTLED_DIFFERENTLY' USING ERRCODE = '23505';
    END IF;
    RETURN jsonb_build_object('advice_id', p_advice_id, 'status', 'settled',
      'settlement_value', p_settlement_value, 'already_applied', true);
  END IF;
  IF v_advice.status IS DISTINCT FROM 'at_gate' THEN
    RAISE EXCEPTION 'RETURN_NOT_AT_GATE' USING ERRCODE = '55000';
  END IF;

  IF p_settlement_value > 0 THEN
    IF v_advice.company_id IS NULL THEN
      RAISE EXCEPTION 'RETURN_ORDER_COMPANY_REQUIRED' USING ERRCODE = '55000';
    END IF;
    SELECT w.entry_id, w.balance INTO STRICT v_entry, v_balance
    FROM public.record_wallet_entry_v1(
      v_advice.company_id, 'credit', p_settlement_value, 'INR', NULL, NULL, NULL,
      'CENTRAL_FINANCE', v_source, 'Inward material advice settlement',
      'return-settlement:' || v_source, 'return-settlement:' || v_source, v_actor) w;
  END IF;

  UPDATE public.inward_material_advice
  SET status = 'settled', fault_attribution = p_fault_attribution, fault_department = v_department,
      settlement_value = p_settlement_value, settled_by = v_actor, settled_at = now()
  WHERE id = p_advice_id;

  INSERT INTO public.audit_logs (actor_id, module_name, entity_name, entity_id, action_type, old_value, new_value, risk_level)
  VALUES (v_actor, 'finance', 'inward_material_advice', p_advice_id::text, 'return_settlement_executed',
    jsonb_build_object('status', v_advice.status),
    jsonb_build_object('status', 'settled', 'company_id', v_advice.company_id,
      'expected_value', v_advice.expected_value, 'settlement_value', p_settlement_value,
      'loss', greatest(coalesce(v_advice.expected_value, 0) - p_settlement_value, 0),
      'fault_attribution', p_fault_attribution, 'fault_department', v_department,
      'wallet_entry_id', v_entry, 'resulting_wallet_balance', v_balance),
    'high');

  RETURN jsonb_build_object('advice_id', p_advice_id, 'status', 'settled',
    'settlement_value', p_settlement_value, 'wallet_entry_id', v_entry,
    'wallet_balance', v_balance, 'already_applied', false);
END;
$function$;

-- ---------------------------------------------------------------------------
-- 3. Audit-log archive. audit_logs stays append-only. The single exception: the
--    table owner (only reachable by clients through archive_audit_logs_v1) may
--    delete a row older than 90 days once an identical copy is in archive_logs.
--    The archive itself becomes append-only and admin-readable.
-- ---------------------------------------------------------------------------
-- A separate function: prevent_audit_log_mutation() also guards other tables.
CREATE OR REPLACE FUNCTION public.guard_audit_log_delete_v1()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF current_user = (SELECT pg_catalog.pg_get_userbyid(c.relowner) FROM pg_catalog.pg_class c WHERE c.oid = TG_RELID)
     AND OLD.created_at < now() - interval '90 days'
     AND EXISTS (
       SELECT 1 FROM public.archive_logs a
       WHERE a.id = OLD.id
         AND (a.actor_id, a.module_name, a.entity_name, a.entity_id, a.action_type,
              a.old_value, a.new_value, a.reason, a.created_at, a.risk_level)
             IS NOT DISTINCT FROM
             (OLD.actor_id, OLD.module_name, OLD.entity_name, OLD.entity_id, OLD.action_type,
              OLD.old_value, OLD.new_value, OLD.reason, OLD.created_at, OLD.risk_level)
     ) THEN
    RETURN OLD;
  END IF;
  RAISE EXCEPTION 'audit_logs are append-only (%)', TG_OP USING ERRCODE = 'P0001';
END;
$function$;

DROP TRIGGER IF EXISTS trg_audit_logs_no_delete ON public.audit_logs;
CREATE TRIGGER trg_audit_logs_no_delete
  BEFORE DELETE ON public.audit_logs
  FOR EACH ROW EXECUTE FUNCTION public.guard_audit_log_delete_v1();

CREATE OR REPLACE FUNCTION public.prevent_archive_log_mutation()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  RAISE EXCEPTION 'archive_logs are append-only (%)', TG_OP USING ERRCODE = 'P0001';
END;
$function$;

DROP TRIGGER IF EXISTS trg_archive_logs_append_only ON public.archive_logs;
CREATE TRIGGER trg_archive_logs_append_only
  BEFORE UPDATE OR DELETE ON public.archive_logs
  FOR EACH ROW EXECUTE FUNCTION public.prevent_archive_log_mutation();

DROP POLICY IF EXISTS "Admins manage archive_logs" ON public.archive_logs;
DROP POLICY IF EXISTS archive_logs_staff_insert ON public.archive_logs;
DROP POLICY IF EXISTS "Admins read archive_logs" ON public.archive_logs;
CREATE POLICY "Admins read archive_logs" ON public.archive_logs
  FOR SELECT TO authenticated
  USING (public.is_admin());

CREATE OR REPLACE FUNCTION public.archive_audit_logs_v1(p_batch_limit integer DEFAULT 5000)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid := auth.uid();
  v_cutoff timestamptz := now() - interval '90 days';
  v_ids uuid[];
  v_archived integer;
  v_deleted integer;
  v_remaining bigint;
BEGIN
  IF v_actor IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'AUDIT_ARCHIVE_ADMIN_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_batch_limit IS NULL OR p_batch_limit NOT BETWEEN 1 AND 10000 THEN
    RAISE EXCEPTION 'AUDIT_ARCHIVE_BATCH_INVALID' USING ERRCODE = '22023';
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('audit-log-archive', 0));

  SELECT array_agg(s.id) INTO v_ids
  FROM (
    SELECT id FROM public.audit_logs WHERE created_at < v_cutoff
    ORDER BY created_at, id LIMIT p_batch_limit
  ) s;
  IF v_ids IS NULL THEN
    RETURN jsonb_build_object('archived', 0, 'remaining', 0, 'cutoff', v_cutoff);
  END IF;

  INSERT INTO public.archive_logs
    (id, actor_id, module_name, entity_name, entity_id, action_type, old_value, new_value, reason, created_at, risk_level)
  SELECT id, actor_id, module_name, entity_name, entity_id, action_type, old_value, new_value, reason, created_at, risk_level
  FROM public.audit_logs WHERE id = ANY (v_ids);
  GET DIAGNOSTICS v_archived = ROW_COUNT;

  DELETE FROM public.audit_logs WHERE id = ANY (v_ids);
  GET DIAGNOSTICS v_deleted = ROW_COUNT;
  IF v_archived <> cardinality(v_ids) OR v_deleted <> v_archived THEN
    RAISE EXCEPTION 'AUDIT_ARCHIVE_COUNT_MISMATCH' USING ERRCODE = '40001';
  END IF;

  SELECT count(*) INTO v_remaining FROM public.audit_logs WHERE created_at < v_cutoff;
  INSERT INTO public.audit_logs (actor_id, module_name, entity_name, action_type, new_value, risk_level)
  VALUES (v_actor, 'audit', 'audit_logs', 'audit_logs_archived',
    jsonb_build_object('archived', v_archived, 'remaining', v_remaining, 'cutoff', v_cutoff), 'high');

  RETURN jsonb_build_object('archived', v_archived, 'remaining', v_remaining, 'cutoff', v_cutoff);
END;
$function$;

REVOKE ALL ON FUNCTION public.adjust_factory_stock_v1(uuid, text, numeric, uuid, text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.settle_order_return_v1(uuid, numeric) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.settle_inward_advice_v1(uuid, numeric, text, text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.archive_audit_logs_v1(integer) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.guard_audit_log_delete_v1() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.prevent_archive_log_mutation() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.adjust_factory_stock_v1(uuid, text, numeric, uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.settle_order_return_v1(uuid, numeric) TO authenticated;
GRANT EXECUTE ON FUNCTION public.settle_inward_advice_v1(uuid, numeric, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.archive_audit_logs_v1(integer) TO authenticated;

COMMIT;
