-- Core P0 database hardening (additive; signatures, defaults, SECURITY DEFINER, search_path and grants preserved).
--
-- P0-03  Trace ols_* tables: drop the permissive `ols_auth_read` (qual = true) where the staff-only
--        `trace_internal_read` policy exists, and revoke raw DML/TRUNCATE/REFERENCES/TRIGGER (and anon SELECT).
-- P0-02  Invoice-scope finance holds block dispatch; INVOICE scope now takes the dispatch-eligibility locks.
-- P0-04  Remaining role lookups require users.is_active IS TRUE (production jobs, RGS reserve/shortage, store fallback).
-- P1-15  reserve_rgs_stock correlation replay is bound to the full request payload.
-- P1-13  Finance second-approval / release replay is answered before terminal-state errors;
--        decided second approvals leave the queue.
-- P1-07  Buyer price validity uses the IST calendar date (database TimeZone is UTC); the buyer price list now
--        returns NULL MOQ/increment where the B2B rule disables MOQ, matching the authority resolver.
-- Deliberately untouched: get_user_role / get_my_role_keys, P0-01 and enforce_rgs_factory_line_reference_v1.

-- P0-03 ------------------------------------------------------------------------------------------------
do $ols$
declare
  r record;
begin
  for r in
    select c.oid, c.relname
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public' and c.relkind in ('r', 'p') and c.relname like 'ols\_%'
  loop
    if exists (select 1 from pg_policy p where p.polrelid = r.oid and p.polname = 'trace_internal_read')
       and exists (select 1 from pg_policy p where p.polrelid = r.oid and p.polname = 'ols_auth_read') then
      execute format('drop policy ols_auth_read on public.%I', r.relname);
    end if;
    execute format('revoke all privileges on table public.%I from anon', r.relname);
    execute format('revoke insert, update, delete, truncate, references, trigger on table public.%I from authenticated', r.relname);
  end loop;
end;
$ols$;

CREATE OR REPLACE FUNCTION public.assert_no_blocking_finance_hold_v1(p_order_id uuid)
RETURNS void
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_order public.orders%rowtype;
BEGIN
  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id;
  IF NOT FOUND THEN RETURN; END IF;
  IF EXISTS (
    SELECT 1
      FROM public.finance_control_events h
     WHERE h.control_kind = 'HOLD'
       AND h.decision = 'APPLIED'
       AND h.blocking
       AND NOT public.finance_control_event_has_active_neutralizer_v1(h.id)
       AND (h.prior_event_id IS NULL OR NOT public.finance_control_event_has_active_neutralizer_v1(h.prior_event_id))
       AND (
         (h.scope = 'DISPATCH' AND (h.order_id IS NULL OR h.order_id = p_order_id))
         OR (h.scope = 'ORDER' AND h.order_id = p_order_id)
         OR (h.scope = 'COMPANY' AND h.company_id = v_order.company_id)
         OR (h.scope = 'INVOICE' AND EXISTS (
               SELECT 1 FROM public.final_invoices fi
                WHERE fi.id = h.final_invoice_id AND fi.order_id = p_order_id))
       )
  ) THEN
    RAISE EXCEPTION 'FINANCE_BLOCKING_HOLD_ACTIVE' USING ERRCODE = '55000';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.apply_finance_hold_v1(
  p_company_id uuid,
  p_order_id uuid,
  p_final_invoice_id uuid,
  p_scope text,
  p_amount numeric,
  p_reason text,
  p_evidence_reference text,
  p_correlation_id text,
  p_idempotency_key text,
  p_actor_id uuid DEFAULT auth.uid()
) RETURNS TABLE(control_event_id uuid, decision text, requires_second_approval boolean, already_applied boolean)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions
AS $$
DECLARE
  v_actor uuid := coalesce(p_actor_id, auth.uid());
  v_role text;
  v_scope text := upper(btrim(coalesce(p_scope, '')));
  v_threshold numeric := 100000;
  v_requires_second boolean := false;
  v_blocking boolean := false;
  v_decision text := 'APPLIED';
  v_existing public.finance_control_idempotency%rowtype;
  v_event public.finance_control_events%rowtype;
  v_fingerprint text;
  v_response jsonb;
  v_lock_order_id uuid;
BEGIN
  IF v_scope NOT IN ('COMPANY','ORDER','INVOICE','DISPATCH')
     OR p_amount IS NULL OR p_amount < 0
     OR length(btrim(coalesce(p_reason, ''))) < 5
     OR nullif(btrim(p_evidence_reference), '') IS NULL
     OR nullif(btrim(p_correlation_id), '') IS NULL
     OR nullif(btrim(p_idempotency_key), '') IS NULL THEN
    RAISE EXCEPTION 'FINANCE_HOLD_EVIDENCE_REQUIRED' USING ERRCODE = 'P0001';
  END IF;
  IF v_scope IN ('ORDER','DISPATCH') AND p_order_id IS NULL THEN
    RAISE EXCEPTION 'FINANCE_HOLD_ORDER_REQUIRED' USING ERRCODE = 'P0001';
  END IF;
  IF v_scope = 'INVOICE' AND p_final_invoice_id IS NULL THEN
    RAISE EXCEPTION 'FINANCE_HOLD_INVOICE_REQUIRED' USING ERRCODE = 'P0001';
  END IF;
  IF v_scope IN ('ORDER','DISPATCH') AND p_order_id IS NOT NULL
     AND NOT EXISTS (
       SELECT 1 FROM public.orders o WHERE o.id = p_order_id AND o.company_id = p_company_id
     ) THEN
    RAISE EXCEPTION 'FINANCE_HOLD_ORDER_COMPANY_MISMATCH' USING ERRCODE = '42501';
  END IF;
  IF v_scope = 'INVOICE' AND p_final_invoice_id IS NOT NULL
     AND NOT EXISTS (
       SELECT 1 FROM public.final_invoices fi
        WHERE fi.id = p_final_invoice_id AND fi.company_id = p_company_id
     ) THEN
    RAISE EXCEPTION 'FINANCE_HOLD_INVOICE_COMPANY_MISMATCH' USING ERRCODE = '42501';
  END IF;
  v_role := public.assert_finance_clearance_actor_v1(v_actor);
  IF p_amount >= v_threshold THEN
    v_requires_second := true;
    v_blocking := false;
    v_decision := 'PENDING';
  ELSE
    v_blocking := true;
    v_decision := 'APPLIED';
  END IF;
  v_fingerprint := encode(extensions.digest(jsonb_build_object(
    'company_id', p_company_id, 'order_id', p_order_id, 'final_invoice_id', p_final_invoice_id,
    'scope', v_scope, 'amount', p_amount, 'reason', btrim(p_reason),
    'evidence_reference', btrim(p_evidence_reference), 'correlation_id', btrim(p_correlation_id)
  )::text, 'sha256'), 'hex');
  SELECT * INTO v_existing FROM public.finance_control_idempotency WHERE idempotency_key = btrim(p_idempotency_key) FOR UPDATE;
  IF FOUND THEN
    IF v_existing.actor_id IS DISTINCT FROM v_actor OR v_existing.request_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION 'FINANCE_HOLD_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN QUERY SELECT
      (v_existing.response->>'control_event_id')::uuid,
      v_existing.response->>'decision',
      coalesce((v_existing.response->>'requires_second_approval')::boolean, false),
      true;
    RETURN;
  END IF;
  IF v_scope IN ('ORDER','DISPATCH','COMPANY','INVOICE') THEN
    v_lock_order_id := coalesce(p_order_id, (SELECT fi.order_id FROM public.final_invoices fi WHERE fi.id = p_final_invoice_id));
    IF v_lock_order_id IS NOT NULL THEN
      PERFORM public.lock_finance_dispatch_eligibility_v1(v_lock_order_id);
    END IF;
    PERFORM public.lock_finance_dispatch_eligibility_company_v1(p_company_id);
  END IF;
  INSERT INTO public.finance_control_events(
    company_id, order_id, final_invoice_id, control_kind, scope, blocking, amount, decision,
    reason, evidence_reference, actor_id, actor_role, correlation_id, idempotency_key
  ) VALUES (
    p_company_id, p_order_id, p_final_invoice_id, 'HOLD', v_scope, v_blocking, p_amount, v_decision,
    btrim(p_reason), btrim(p_evidence_reference), v_actor, v_role, btrim(p_correlation_id), btrim(p_idempotency_key)
  ) RETURNING * INTO v_event;
  v_response := jsonb_build_object(
    'control_event_id', v_event.id, 'decision', v_event.decision,
    'requires_second_approval', v_requires_second, 'blocking', v_blocking
  );
  INSERT INTO public.finance_control_idempotency(idempotency_key, operation, request_fingerprint, control_event_id, actor_id, response)
  VALUES (btrim(p_idempotency_key), 'APPLY_HOLD', v_fingerprint, v_event.id, v_actor, v_response);
  RETURN QUERY SELECT v_event.id, v_event.decision, v_requires_second, false;
END;
$$;

CREATE OR REPLACE FUNCTION public.decide_finance_second_approval_v1(
  p_pending_hold_event_id uuid,
  p_approve boolean,
  p_reason text,
  p_evidence_reference text,
  p_correlation_id text,
  p_idempotency_key text,
  p_actor_id uuid DEFAULT auth.uid()
) RETURNS TABLE(control_event_id uuid, decision text, already_decided boolean)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions
AS $$
DECLARE
  v_actor uuid := coalesce(p_actor_id, auth.uid());
  v_role text;
  v_hold public.finance_control_events%rowtype;
  v_existing public.finance_control_idempotency%rowtype;
  v_event public.finance_control_events%rowtype;
  v_decision text := CASE WHEN p_approve THEN 'APPROVED' ELSE 'REJECTED' END;
  v_fingerprint text;
  v_response jsonb;
  v_lock_order_id uuid;
BEGIN
  v_role := public.assert_finance_clearance_actor_v1(v_actor);
  IF length(btrim(coalesce(p_reason, ''))) < 5
     OR nullif(btrim(p_evidence_reference), '') IS NULL
     OR nullif(btrim(p_correlation_id), '') IS NULL
     OR nullif(btrim(p_idempotency_key), '') IS NULL THEN
    RAISE EXCEPTION 'FINANCE_SECOND_APPROVAL_EVIDENCE_REQUIRED' USING ERRCODE = 'P0001';
  END IF;
  
  v_fingerprint := encode(extensions.digest(jsonb_build_object(
    'pending_hold_event_id', p_pending_hold_event_id, 'approve', p_approve,
    'reason', btrim(p_reason), 'evidence_reference', btrim(p_evidence_reference),
    'correlation_id', btrim(p_correlation_id)
  )::text, 'sha256'), 'hex');
  SELECT * INTO v_existing FROM public.finance_control_idempotency WHERE idempotency_key = btrim(p_idempotency_key) FOR UPDATE;
  IF FOUND THEN
    IF v_existing.actor_id IS DISTINCT FROM v_actor OR v_existing.request_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION 'FINANCE_SECOND_APPROVAL_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN QUERY SELECT (v_existing.response->>'control_event_id')::uuid, v_existing.response->>'decision', true;
    RETURN;
  END IF;
  SELECT * INTO v_hold FROM public.finance_control_events WHERE id = p_pending_hold_event_id FOR UPDATE;
  -- Overlapping retry: the first request may have committed while this one waited for the hold lock.
  SELECT * INTO v_existing FROM public.finance_control_idempotency WHERE idempotency_key = btrim(p_idempotency_key) FOR UPDATE;
  IF FOUND THEN
    IF v_existing.actor_id IS DISTINCT FROM v_actor OR v_existing.request_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION 'FINANCE_SECOND_APPROVAL_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN QUERY SELECT (v_existing.response->>'control_event_id')::uuid, v_existing.response->>'decision', true;
    RETURN;
  END IF;
  -- FOUND now reflects the replay lookup above, so test the locked row directly.
  IF v_hold.id IS NULL OR v_hold.control_kind <> 'HOLD' OR v_hold.decision <> 'PENDING' THEN
    RAISE EXCEPTION 'FINANCE_HOLD_NOT_PENDING' USING ERRCODE = '55000';
  END IF;
  IF v_hold.actor_id = v_actor THEN
    RAISE EXCEPTION 'FINANCE_SECOND_APPROVAL_MAKER_CHECKER' USING ERRCODE = '42501';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.finance_control_events s
     WHERE s.prior_event_id = p_pending_hold_event_id AND s.control_kind = 'SECOND_APPROVAL'
  ) THEN
    RAISE EXCEPTION 'FINANCE_SECOND_APPROVAL_ALREADY_DECIDED' USING ERRCODE = '55000';
  END IF;
  IF v_hold.scope IN ('ORDER','DISPATCH','COMPANY','INVOICE') THEN
    v_lock_order_id := coalesce(v_hold.order_id, (SELECT fi.order_id FROM public.final_invoices fi WHERE fi.id = v_hold.final_invoice_id));
    IF v_lock_order_id IS NOT NULL THEN
      PERFORM public.lock_finance_dispatch_eligibility_v1(v_lock_order_id);
    END IF;
    PERFORM public.lock_finance_dispatch_eligibility_company_v1(v_hold.company_id);
  END IF;
  INSERT INTO public.finance_control_events(
    company_id, order_id, final_invoice_id, control_kind, scope, blocking, amount, prior_event_id, decision,
    reason, evidence_reference, actor_id, actor_role, approver_id, correlation_id, idempotency_key
  ) VALUES (
    v_hold.company_id, v_hold.order_id, v_hold.final_invoice_id, 'SECOND_APPROVAL', v_hold.scope,
    p_approve, v_hold.amount, p_pending_hold_event_id, v_decision, btrim(p_reason), btrim(p_evidence_reference),
    v_hold.actor_id, v_hold.actor_role, v_actor, btrim(p_correlation_id), btrim(p_idempotency_key)
  ) RETURNING * INTO v_event;
  IF p_approve THEN
    INSERT INTO public.finance_control_events(
      company_id, order_id, final_invoice_id, control_kind, scope, blocking, amount, prior_event_id, decision,
      reason, evidence_reference, actor_id, actor_role, approver_id, correlation_id, idempotency_key
    ) VALUES (
      v_hold.company_id, v_hold.order_id, v_hold.final_invoice_id, 'HOLD', v_hold.scope, true, v_hold.amount,
      p_pending_hold_event_id, 'APPLIED', btrim(p_reason), btrim(p_evidence_reference), v_hold.actor_id,
      v_hold.actor_role, v_actor, btrim(p_correlation_id), btrim(p_idempotency_key) || ':applied'
    );
  END IF;
  v_response := jsonb_build_object('control_event_id', v_event.id, 'decision', v_decision);
  INSERT INTO public.finance_control_idempotency(idempotency_key, operation, request_fingerprint, control_event_id, actor_id, response)
  VALUES (btrim(p_idempotency_key), 'SECOND_APPROVAL', v_fingerprint, v_event.id, v_actor, v_response);
  RETURN QUERY SELECT v_event.id, v_decision, false;
END;
$$;

CREATE OR REPLACE FUNCTION public.release_finance_hold_v1(
  p_hold_event_id uuid,
  p_reason text,
  p_evidence_reference text,
  p_correlation_id text,
  p_idempotency_key text,
  p_actor_id uuid DEFAULT auth.uid()
) RETURNS TABLE(control_event_id uuid, decision text, already_released boolean)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions
AS $$
DECLARE
  v_actor uuid := coalesce(p_actor_id, auth.uid());
  v_role text;
  v_hold public.finance_control_events%rowtype;
  v_existing public.finance_control_idempotency%rowtype;
  v_event public.finance_control_events%rowtype;
  v_fingerprint text;
  v_response jsonb;
  v_lock_order_id uuid;
BEGIN
  v_role := public.assert_finance_clearance_actor_v1(v_actor);
  IF length(btrim(coalesce(p_reason, ''))) < 5
     OR nullif(btrim(p_evidence_reference), '') IS NULL
     OR nullif(btrim(p_correlation_id), '') IS NULL
     OR nullif(btrim(p_idempotency_key), '') IS NULL THEN
    RAISE EXCEPTION 'FINANCE_RELEASE_EVIDENCE_REQUIRED' USING ERRCODE = 'P0001';
  END IF;
  
  v_fingerprint := encode(extensions.digest(jsonb_build_object(
    'hold_event_id', p_hold_event_id, 'reason', btrim(p_reason),
    'evidence_reference', btrim(p_evidence_reference), 'correlation_id', btrim(p_correlation_id)
  )::text, 'sha256'), 'hex');
  SELECT * INTO v_existing FROM public.finance_control_idempotency WHERE idempotency_key = btrim(p_idempotency_key) FOR UPDATE;
  IF FOUND THEN
    IF v_existing.actor_id IS DISTINCT FROM v_actor OR v_existing.request_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION 'FINANCE_RELEASE_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN QUERY SELECT (v_existing.response->>'control_event_id')::uuid, 'RELEASED'::text, true;
    RETURN;
  END IF;
  SELECT * INTO v_hold FROM public.finance_control_events WHERE id = p_hold_event_id;
  IF NOT FOUND OR v_hold.control_kind <> 'HOLD' THEN
    RAISE EXCEPTION 'FINANCE_HOLD_NOT_FOUND' USING ERRCODE = 'P0001';
  END IF;
  IF v_hold.decision = 'PENDING' THEN
    RAISE EXCEPTION 'FINANCE_HOLD_PENDING_APPROVAL' USING ERRCODE = '55000';
  END IF;
  
  IF v_hold.scope IN ('ORDER','DISPATCH','COMPANY','INVOICE') THEN
    v_lock_order_id := coalesce(v_hold.order_id, (SELECT fi.order_id FROM public.final_invoices fi WHERE fi.id = v_hold.final_invoice_id));
    IF v_lock_order_id IS NOT NULL THEN
      PERFORM public.lock_finance_dispatch_eligibility_v1(v_lock_order_id);
    END IF;
    PERFORM public.lock_finance_dispatch_eligibility_company_v1(v_hold.company_id);
  END IF;
  -- Overlapping retry: the first request may have committed while this one waited for the dispatch locks.
  SELECT * INTO v_existing FROM public.finance_control_idempotency WHERE idempotency_key = btrim(p_idempotency_key) FOR UPDATE;
  IF FOUND THEN
    IF v_existing.actor_id IS DISTINCT FROM v_actor OR v_existing.request_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION 'FINANCE_RELEASE_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN QUERY SELECT (v_existing.response->>'control_event_id')::uuid, 'RELEASED'::text, true;
    RETURN;
  END IF;
  -- Terminal-state check runs only after the locks and the replay recheck, so an overlapping retry replays.
  IF EXISTS (
    SELECT 1 FROM public.finance_control_events r
     WHERE r.prior_event_id = p_hold_event_id AND r.control_kind = 'RELEASE' AND r.decision = 'RELEASED'
  ) THEN
    RAISE EXCEPTION 'FINANCE_HOLD_ALREADY_RELEASED' USING ERRCODE = '55000';
  END IF;
  INSERT INTO public.finance_control_events(
    company_id, order_id, final_invoice_id, control_kind, scope, blocking, amount, prior_event_id, decision,
    reason, evidence_reference, actor_id, actor_role, correlation_id, idempotency_key
  ) VALUES (
    v_hold.company_id, v_hold.order_id, v_hold.final_invoice_id, 'RELEASE', v_hold.scope, false, v_hold.amount,
    p_hold_event_id, 'RELEASED', btrim(p_reason), btrim(p_evidence_reference), v_actor, v_role,
    btrim(p_correlation_id), btrim(p_idempotency_key)
  ) RETURNING * INTO v_event;
  v_response := jsonb_build_object('control_event_id', v_event.id, 'decision', 'RELEASED');
  INSERT INTO public.finance_control_idempotency(idempotency_key, operation, request_fingerprint, control_event_id, actor_id, response)
  VALUES (btrim(p_idempotency_key), 'RELEASE_HOLD', v_fingerprint, v_event.id, v_actor, v_response);
  RETURN QUERY SELECT v_event.id, 'RELEASED'::text, false;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_finance_control_projection_v1(
  p_company_id uuid,
  p_order_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_adjustments jsonb;
  v_pending_approvals jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_internal_staff(auth.uid()) THEN
    RAISE EXCEPTION 'FINANCE_CONTROL_PROJECTION_INTERNAL_ONLY' USING ERRCODE = '42501';
  END IF;
  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'adjustment_id', a.id,
    'order_id', a.order_id,
    'final_invoice_id', a.final_invoice_id,
    'adjustment_type', a.adjustment_type,
    'amount', a.amount,
    'adjustment_source', a.adjustment_source,
    'created_at', a.created_at
  ) ORDER BY a.created_at DESC), '[]'::jsonb)
    INTO v_adjustments
    FROM public.commercial_adjustments a
    JOIN public.final_invoices fi ON fi.id = a.final_invoice_id
   WHERE fi.company_id = p_company_id
     AND (p_order_id IS NULL OR a.order_id = p_order_id);
  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'control_event_id', e.id,
    'company_id', e.company_id,
    'order_id', e.order_id,
    'scope', e.scope,
    'amount', e.amount,
    'reason', e.reason,
    'created_at', e.created_at
  ) ORDER BY e.created_at DESC), '[]'::jsonb)
    INTO v_pending_approvals
    FROM public.finance_control_events e
   WHERE e.company_id = p_company_id
     AND e.control_kind = 'HOLD'
     AND e.decision = 'PENDING'
     AND NOT EXISTS (
       SELECT 1 FROM public.finance_control_events s
        WHERE s.prior_event_id = e.id AND s.control_kind = 'SECOND_APPROVAL')
     AND (p_order_id IS NULL OR e.order_id IS NULL OR e.order_id = p_order_id);
  RETURN jsonb_build_object(
    'company_id', p_company_id,
    'order_filter', p_order_id,
    'ar_ageing', public.get_company_ar_ageing_facts_v1(p_company_id),
    'portfolio_exposure', public.get_portfolio_exposure_facts_v1(p_company_id),
    'ledger_disputes', coalesce((
      SELECT jsonb_agg(jsonb_build_object(
        'dispute_id', ld.dispute_id,
        'ledger_id', ld.ledger_id,
        'current_status', ld.current_status,
        'description', ld.description,
        'latest_event_at', ld.latest_event_at
      ) ORDER BY ld.latest_event_at DESC NULLS LAST)
        FROM public.ledger_dispute_authority_v1 ld
       WHERE ld.company_id = p_company_id
         AND ld.current_status IN ('OPEN','INVESTIGATING')
    ), '[]'::jsonb),
    'active_holds', coalesce((
      SELECT jsonb_agg(jsonb_build_object(
        'control_event_id', f.control_event_id,
        'order_id', f.order_id,
        'scope', f.scope,
        'amount', f.amount,
        'reason', f.reason,
        'created_at', f.created_at
      ) ORDER BY f.created_at DESC)
        FROM public.finance_control_authority_v1 f
       WHERE f.company_id = p_company_id
         AND f.active_blocking_hold
         AND (p_order_id IS NULL OR f.order_id IS NULL OR f.order_id = p_order_id)
    ), '[]'::jsonb),
    'adjustments', v_adjustments,
    'second_approval_queue', v_pending_approvals,
    'facts_as_of', statement_timestamp(),
    'projection_read_only', true
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.accept_production_job(
  p_job_id uuid,
  p_batch_number text,
  p_correlation_id text
)
RETURNS public.production_jobs
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_job public.production_jobs%ROWTYPE;
BEGIN
  SELECT role INTO v_actor_role FROM public.users WHERE id = v_actor_id AND is_active IS TRUE;
  IF v_actor_id IS NULL OR NOT public.is_staff_role(v_actor_role) THEN
    RAISE EXCEPTION 'Not authorised' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_job FROM public.production_jobs WHERE id = p_job_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Production job not found'; END IF;
  IF public.role_canonical_department(v_actor_role) IS DISTINCT FROM v_job.canonical_department
     AND upper(coalesce(v_actor_role,'')) NOT IN ('SUPER_ADMIN','ADMIN','OPERATIONS_MANAGER','PRODUCTION_MANAGER') THEN
    RAISE EXCEPTION 'Actor is not authorised for department %', v_job.canonical_department USING ERRCODE = '42501';
  END IF;
  IF v_job.status = 'accepted' THEN
    RETURN v_job; -- idempotent replay
  END IF;
  IF v_job.status <> 'pending' THEN
    RAISE EXCEPTION 'Job is not pending';
  END IF;

  UPDATE public.production_jobs
  SET status = 'accepted', assigned_to = v_actor_id,
      batch_number = coalesce(p_batch_number, batch_number), updated_at = now()
  WHERE id = p_job_id
  RETURNING * INTO v_job;

  RETURN v_job;
END;
$$;

CREATE OR REPLACE FUNCTION public.start_production_job(
  p_job_id uuid,
  p_correlation_id text
)
RETURNS public.production_jobs
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_job public.production_jobs%ROWTYPE;
BEGIN
  SELECT role INTO v_actor_role FROM public.users WHERE id = v_actor_id AND is_active IS TRUE;
  IF v_actor_id IS NULL OR NOT (public.is_staff_role(v_actor_role)) THEN
    RAISE EXCEPTION 'Not authorised' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_job FROM public.production_jobs WHERE id = p_job_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Production job not found'; END IF;

  IF public.role_canonical_department(v_actor_role) IS DISTINCT FROM v_job.canonical_department
     AND upper(coalesce(v_actor_role,'')) NOT IN ('SUPER_ADMIN','ADMIN','OPERATIONS_MANAGER','PRODUCTION_MANAGER') THEN
    RAISE EXCEPTION 'Actor is not authorised for department %', v_job.canonical_department USING ERRCODE = '42501';
  END IF;
  IF v_job.status = 'in_production' THEN
    RETURN v_job; -- idempotent replay: already started
  END IF;
  IF v_job.status NOT IN ('pending', 'accepted') THEN
    RAISE EXCEPTION 'Job is not in a startable state';
  END IF;

  UPDATE public.production_jobs
  SET status = 'in_production', stage = 'processing', started_at = now(),
      assigned_to = coalesce(assigned_to, v_actor_id), updated_at = now()
  WHERE id = p_job_id
  RETURNING * INTO v_job;

  RETURN v_job;
END;
$$;

CREATE OR REPLACE FUNCTION public.reserve_rgs_stock(
  p_reservation_number text, p_order_id uuid, p_product_id uuid, p_sku text, p_requested_qty numeric,
  p_source_department text, p_correlation_id text, p_priority text DEFAULT 'normal',
  p_location_code text DEFAULT 'FINISHED_GOODS', p_queue_item_id uuid DEFAULT NULL, p_customer_id uuid DEFAULT NULL,
  p_demand_source_type text DEFAULT 'b2b', p_demand_reference text DEFAULT NULL
)
RETURNS public.inventory_reservations LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_actor_id uuid := auth.uid(); v_existing public.inventory_reservations%ROWTYPE; v_balance record; v_reserve_qty numeric; v_status text;
BEGIN
  IF v_actor_id IS NULL OR NOT public.is_inventory_manage_role((SELECT role FROM public.users WHERE id = v_actor_id AND is_active IS TRUE))
     AND NOT public.is_inventory_receive_role((SELECT role FROM public.users WHERE id = v_actor_id AND is_active IS TRUE)) THEN
    RAISE EXCEPTION 'Not authorised to reserve RGS stock' USING ERRCODE = '42501';
  END IF;
  PERFORM public.assert_inventory_store_mutation_access(v_actor_id, p_location_code);
  IF p_requested_qty IS NULL OR p_requested_qty <= 0 THEN RAISE EXCEPTION 'Requested quantity must be positive'; END IF;
  IF nullif(btrim(p_correlation_id), '') IS NULL THEN RAISE EXCEPTION 'A correlation id is required'; END IF;
  IF p_demand_source_type NOT IN ('b2b', 'pna', 'outlet', 'internal') THEN RAISE EXCEPTION 'Unknown demand source type %', p_demand_source_type; END IF;
  IF p_demand_source_type = 'b2b' AND p_order_id IS NULL THEN RAISE EXCEPTION 'order_id is required for a b2b demand source'; END IF;
  IF p_demand_source_type <> 'b2b' AND p_order_id IS NOT NULL THEN RAISE EXCEPTION 'order_id must be null for a non-b2b demand source'; END IF;
  SELECT * INTO v_existing FROM public.inventory_reservations WHERE correlation_id = p_correlation_id;
  IF FOUND THEN
    IF v_existing.reserved_by IS DISTINCT FROM v_actor_id
       OR v_existing.order_id IS DISTINCT FROM p_order_id
       OR v_existing.product_id IS DISTINCT FROM p_product_id
       OR v_existing.sku IS DISTINCT FROM p_sku
       OR v_existing.location_code IS DISTINCT FROM p_location_code
       OR v_existing.requested_qty IS DISTINCT FROM p_requested_qty
       OR v_existing.demand_source_type IS DISTINCT FROM p_demand_source_type
       OR v_existing.demand_reference IS DISTINCT FROM p_demand_reference THEN
      RAISE EXCEPTION 'RESERVATION_CORRELATION_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN v_existing;
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_product_id::text || ':' || p_sku || ':' || p_location_code, 0));
  SELECT * INTO v_balance FROM public.inventory_stock_balances WHERE product_id = p_product_id AND sku = p_sku AND location_code = p_location_code FOR UPDATE;
  v_reserve_qty := least(p_requested_qty, coalesce(v_balance.available_qty, 0));
  IF v_reserve_qty > 0 THEN
    IF FOUND THEN UPDATE public.inventory_stock_balances SET available_qty = available_qty - v_reserve_qty, reserved_qty = reserved_qty + v_reserve_qty, version = version + 1, updated_at = now()
      WHERE product_id = p_product_id AND sku = p_sku AND location_code = p_location_code;
    ELSE RAISE EXCEPTION 'Stock balance disappeared during reservation' USING ERRCODE = '40001'; END IF;
  END IF;
  v_status := CASE WHEN v_reserve_qty >= p_requested_qty THEN 'reserved' WHEN v_reserve_qty > 0 THEN 'partially_reserved' ELSE 'pending' END;
  INSERT INTO public.inventory_reservations (reservation_number, order_id, queue_item_id, customer_id, product_id, sku, requested_qty, reserved_qty, reservation_status, reservation_priority, source_department, location_code, reserved_by, correlation_id, demand_source_type, demand_reference)
    VALUES (p_reservation_number, p_order_id, p_queue_item_id, p_customer_id, p_product_id, p_sku, p_requested_qty, v_reserve_qty, v_status, coalesce(p_priority, 'normal'), p_source_department, p_location_code, v_actor_id, p_correlation_id, p_demand_source_type, p_demand_reference)
    RETURNING * INTO v_existing;
  IF v_reserve_qty > 0 THEN INSERT INTO public.inventory_movements (movement_type, reservation_id, product_id, sku, quantity, source_location, actor_id, correlation_id, metadata)
    VALUES ('reservation_created', v_existing.id, p_product_id, p_sku, v_reserve_qty, p_location_code, v_actor_id, p_correlation_id, jsonb_build_object('requested_qty', p_requested_qty, 'demand_source_type', p_demand_source_type)); END IF;
  RETURN v_existing;
END;
$$;

CREATE OR REPLACE FUNCTION public.create_production_shortage_demand(
  p_reservation_id uuid, p_department text, p_priority text, p_correlation_id text
) RETURNS public.production_jobs
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor_id uuid := auth.uid();
  v_reservation public.inventory_reservations%ROWTYPE;
  v_canonical_department text;
  v_shortage numeric;
  v_job public.production_jobs%ROWTYPE;
BEGIN
  IF v_actor_id IS NULL OR NOT public.is_inventory_manage_role(
    (SELECT role FROM public.users WHERE id = v_actor_id AND is_active IS TRUE)
  ) THEN
    RAISE EXCEPTION 'Not authorised to create production shortage demand' USING ERRCODE = '42501';
  END IF;
  IF nullif(btrim(p_correlation_id), '') IS NULL THEN
    RAISE EXCEPTION 'A correlation id is required';
  END IF;

  v_canonical_department := public.canonical_production_department(p_department);
  IF v_canonical_department IS NULL THEN
    RAISE EXCEPTION 'Unknown production department %', p_department;
  END IF;

  SELECT * INTO v_reservation
  FROM public.inventory_reservations WHERE id = p_reservation_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Reservation not found'; END IF;
  IF v_reservation.reservation_status NOT IN ('pending', 'partially_reserved', 'reserved') THEN
    RAISE EXCEPTION 'Reservation % is not eligible for production-shortage routing', p_reservation_id;
  END IF;

  -- A previous partial release reduces reserved_qty already. released_qty is
  -- history, not an additional current cover for this demand.
  v_shortage := v_reservation.requested_qty - v_reservation.reserved_qty
                - v_reservation.fulfilled_qty;
  IF v_shortage <= 0 THEN
    RAISE EXCEPTION 'Reservation % has no shortage to route to production', p_reservation_id;
  END IF;

  -- Keep the existing one-open-job-per-reservation+department authority.
  SELECT * INTO v_job
  FROM public.production_jobs
  WHERE reservation_id = p_reservation_id
    AND canonical_department = v_canonical_department
    AND status NOT IN ('rejected', 'completed', 'transferred');
  IF FOUND THEN RETURN v_job; END IF;

  INSERT INTO public.production_jobs (
    order_id, product_id, department, reservation_id, requested_by, assigned_qty,
    priority, status, stage, correlation_id
  ) VALUES (
    v_reservation.order_id, v_reservation.product_id, v_canonical_department,
    p_reservation_id, v_actor_id, v_shortage, coalesce(p_priority, 'normal'),
    'pending', 'prep', p_correlation_id
  ) RETURNING * INTO v_job;
  RETURN v_job;
END;
$function$;

CREATE OR REPLACE FUNCTION public.assert_inventory_store_mutation_access(
  p_actor uuid,
  p_store_code text
)
RETURNS void
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_role text;
BEGIN
  IF p_actor IS NULL THEN
    RAISE EXCEPTION 'Not authorised' USING ERRCODE = '42501';
  END IF;

  IF public.can_access_b2b_inventory_store(p_actor, p_store_code, 'manage')
     OR public.can_access_b2b_inventory_store(p_actor, p_store_code, 'receive') THEN
    RETURN;
  END IF;

  SELECT role INTO v_role FROM public.users WHERE id = p_actor AND is_active IS TRUE;

  -- Inventory/RGS roles without explicit store assignments retain global authority.
  IF (public.is_inventory_manage_role(v_role) OR public.is_inventory_receive_role(v_role))
     AND NOT EXISTS (
       SELECT 1 FROM public.b2b_inventory_store_assignments a WHERE a.user_id = p_actor
     ) THEN
    RETURN;
  END IF;

  RAISE EXCEPTION 'Not authorised for store %', p_store_code USING ERRCODE = '42501';
END;
$$;

CREATE OR REPLACE FUNCTION public.buyer_product_prices_v1()
RETURNS TABLE(
  product_id uuid,
  selling_price numeric,
  currency text,
  uom text,
  gst_rate numeric,
  tax_inclusive boolean,
  applied_discount_percent numeric,
  minimum_order_quantity numeric,
  minimum_order_uom text,
  order_increment numeric,
  order_increment_uom text,
  valid_from date,
  valid_until date
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
  WITH buyer AS (
    SELECT
      c.id AS company_id,
      greatest(least(coalesce(c.discount_percentage, 0), 100), 0)::numeric AS discount_percent
    FROM public.companies c
    WHERE c.id = public.customer_buyer_eligible_company_id()
  ), ranked_prices AS (
    SELECT
      r.product_id,
      coalesce(r.calculated_price, r.base_price)::numeric AS listed_price,
      r.currency,
      r.uom,
      r.gst_rate,
      coalesce(r.tax_inclusive, false) AS tax_inclusive,
      r.valid_from,
      r.valid_until,
      row_number() OVER (
        PARTITION BY r.product_id
        ORDER BY r.valid_from DESC NULLS LAST,
                 r.approved_at DESC NULLS LAST,
                 r.updated_at DESC NULLS LAST,
                 r.id DESC
      ) AS rn
    FROM public.product_pricing_rules r
    JOIN public.published_products_v1() pp ON pp.product_id = r.product_id
    WHERE lower(coalesce(r.price_channel, '')) = 'b2b'
      AND lower(coalesce(r.approval_status, '')) = 'approved'
      AND coalesce(r.calculated_price, r.base_price) > 0
      AND (r.valid_from IS NULL OR r.valid_from <= (statement_timestamp() AT TIME ZONE 'Asia/Kolkata')::date)
      AND (r.valid_until IS NULL OR r.valid_until >= (statement_timestamp() AT TIME ZONE 'Asia/Kolkata')::date)
  ), b2b_moq AS (
    SELECT
      m.product_id,
      coalesce(m.moq_applicable, true) AS moq_applicable,
      CASE WHEN coalesce(m.moq_applicable, true) THEN m.moq_value::numeric END AS moq_value,
      CASE WHEN coalesce(m.moq_applicable, true) THEN nullif(btrim(m.moq_uom), '') END AS moq_uom,
      CASE WHEN coalesce(m.moq_applicable, true) THEN m.increment_value::numeric END AS increment_value,
      CASE WHEN coalesce(m.moq_applicable, true) THEN nullif(btrim(m.increment_uom), '') END AS increment_uom,
      row_number() OVER (
        PARTITION BY m.product_id
        ORDER BY m.updated_at DESC NULLS LAST, m.created_at DESC NULLS LAST, m.id DESC
      ) AS rn
    FROM public.product_moq_rules m
    WHERE lower(coalesce(m.channel, '')) = 'b2b'
  )
  SELECT
    rp.product_id,
    round(rp.listed_price * (1 - b.discount_percent / 100), 2) AS selling_price,
    coalesce(nullif(btrim(rp.currency), ''), 'INR') AS currency,
    rp.uom,
    rp.gst_rate,
    rp.tax_inclusive,
    b.discount_percent AS applied_discount_percent,
    CASE WHEN bm.product_id IS NOT NULL AND NOT coalesce(bm.moq_applicable, true) THEN NULL ELSE coalesce(bm.moq_value, p.moq_value::numeric, p.moq_packs::numeric, p.moq::numeric) END AS minimum_order_quantity,
    CASE WHEN bm.product_id IS NOT NULL AND NOT coalesce(bm.moq_applicable, true) THEN NULL ELSE coalesce(
      bm.moq_uom,
      nullif(btrim(p.moq_uom), ''),
      CASE WHEN p.moq_packs IS NOT NULL THEN 'pack' END,
      nullif(btrim(p.b2b_uom), ''),
      nullif(btrim(rp.uom), '')
    ) END AS minimum_order_uom,
    CASE WHEN bm.product_id IS NOT NULL AND NOT coalesce(bm.moq_applicable, true) THEN NULL ELSE coalesce(bm.increment_value, p.increment_value::numeric, 1::numeric) END AS order_increment,
    CASE WHEN bm.product_id IS NOT NULL AND NOT coalesce(bm.moq_applicable, true) THEN NULL ELSE coalesce(
      bm.increment_uom,
      nullif(btrim(p.increment_uom), ''),
      nullif(btrim(p.moq_uom), ''),
      nullif(btrim(p.b2b_uom), ''),
      nullif(btrim(rp.uom), '')
    ) END AS order_increment_uom,
    rp.valid_from,
    rp.valid_until
  FROM ranked_prices rp
  CROSS JOIN buyer b
  JOIN public.products p ON p.id = rp.product_id
  LEFT JOIN b2b_moq bm ON bm.product_id = rp.product_id AND bm.rn = 1
  WHERE rp.rn = 1
  ORDER BY rp.product_id;
$$;

create or replace function public.customer_resolve_buyer_product_authority_v1(
  p_company_id uuid,
  p_product_id uuid
)
returns table (
  product_id uuid,
  selling_price numeric,
  currency text,
  uom text,
  gst_rate numeric,
  tax_inclusive boolean,
  minimum_order_quantity numeric,
  minimum_order_uom text,
  order_increment numeric,
  order_increment_uom text,
  min_carton_qty numeric,
  sku text,
  product_name text,
  is_available boolean
)
language sql
stable
security definer
set search_path to pg_catalog, public
as $$
  with company_ctx as (
    select
      c.id as company_id,
      greatest(least(coalesce(c.discount_percentage, 0), 100), 0)::numeric as discount_percent
    from public.companies c
    where c.id = p_company_id
      and lower(coalesce(c.status, '')) in ('active', 'approved')
      and coalesce(c.is_frozen, false) is false
  ), ranked_prices as (
    select
      r.product_id,
      coalesce(r.calculated_price, r.base_price)::numeric as listed_price,
      r.currency,
      r.uom,
      r.gst_rate,
      coalesce(r.tax_inclusive, false) as tax_inclusive,
      row_number() over (
        order by r.valid_from desc nulls last,
                 r.approved_at desc nulls last,
                 r.updated_at desc nulls last,
                 r.id desc
      ) as rn
    from public.product_pricing_rules r
    join public.published_products_v1() pp on pp.product_id = r.product_id
    where r.product_id = p_product_id
      and lower(coalesce(r.price_channel, '')) = 'b2b'
      and lower(coalesce(r.approval_status, '')) = 'approved'
      and coalesce(r.calculated_price, r.base_price) > 0
      and (r.valid_from is null or r.valid_from <= (statement_timestamp() AT TIME ZONE 'Asia/Kolkata')::date)
      and (r.valid_until is null or r.valid_until >= (statement_timestamp() AT TIME ZONE 'Asia/Kolkata')::date)
  ), b2b_moq as (
    select
      m.product_id,
      coalesce(m.moq_applicable, true) as moq_applicable,
      case when coalesce(m.moq_applicable, true) then m.moq_value::numeric end as moq_value,
      case when coalesce(m.moq_applicable, true) then nullif(btrim(m.moq_uom), '') end as moq_uom,
      case when coalesce(m.moq_applicable, true) then m.increment_value::numeric end as increment_value,
      case when coalesce(m.moq_applicable, true) then nullif(btrim(m.increment_uom), '') end as increment_uom,
      m.min_carton_qty::numeric as min_carton_qty
    from public.product_moq_rules m
    where m.product_id = p_product_id
      and lower(coalesce(m.channel, '')) = 'b2b'
    order by m.updated_at desc nulls last, m.created_at desc nulls last, m.id desc
    limit 1
  )
  select
    p.id as product_id,
    round(rp.listed_price * (1 - cc.discount_percent / 100), 2) as selling_price,
    coalesce(nullif(btrim(rp.currency), ''), 'INR') as currency,
    rp.uom,
    rp.gst_rate,
    rp.tax_inclusive,
    case
      when bm.product_id is not null and not coalesce(bm.moq_applicable, true) then null
      else coalesce(bm.moq_value, p.moq_value::numeric, p.moq_packs::numeric, p.moq::numeric)
    end as minimum_order_quantity,
    case
      when bm.product_id is not null and not coalesce(bm.moq_applicable, true) then null
      else coalesce(
        bm.moq_uom,
        nullif(btrim(p.moq_uom), ''),
        case when p.moq_packs is not null then 'pack' end,
        nullif(btrim(p.b2b_uom), ''),
        nullif(btrim(rp.uom), '')
      )
    end as minimum_order_uom,
    case
      when bm.product_id is not null and not coalesce(bm.moq_applicable, true) then null
      else coalesce(bm.increment_value, p.increment_value::numeric, 1::numeric)
    end as order_increment,
    case
      when bm.product_id is not null and not coalesce(bm.moq_applicable, true) then null
      else coalesce(
        bm.increment_uom,
        nullif(btrim(p.increment_uom), ''),
        nullif(btrim(p.moq_uom), ''),
        nullif(btrim(p.b2b_uom), ''),
        nullif(btrim(rp.uom), '')
      )
    end as order_increment_uom,
    bm.min_carton_qty,
    nullif(btrim(p.sku), '') as sku,
    coalesce(nullif(btrim(p.product_name), ''), nullif(btrim(p.name), ''), 'Product') as product_name,
    (rp.product_id is not null) as is_available
  from public.products p
  cross join company_ctx cc
  left join ranked_prices rp on rp.product_id = p.id and rp.rn = 1
  left join b2b_moq bm on bm.product_id = p.id
  where p.id = p_product_id
    and cc.company_id is not null;
$$;

-- Grants: re-stated explicitly so they are unchanged by this migration (verified against the live ACLs).
REVOKE ALL ON FUNCTION public.accept_production_job(uuid,text,text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.accept_production_job(uuid,text,text) TO authenticated;
REVOKE ALL ON FUNCTION public.apply_finance_hold_v1(uuid,uuid,uuid,text,numeric,text,text,text,text,uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.apply_finance_hold_v1(uuid,uuid,uuid,text,numeric,text,text,text,text,uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.assert_inventory_store_mutation_access(uuid,text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.assert_no_blocking_finance_hold_v1(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.assert_no_blocking_finance_hold_v1(uuid) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.buyer_product_prices_v1() FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.buyer_product_prices_v1() TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.create_production_shortage_demand(uuid,text,text,text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.create_production_shortage_demand(uuid,text,text,text) TO authenticated;
REVOKE ALL ON FUNCTION public.customer_resolve_buyer_product_authority_v1(uuid,uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.customer_resolve_buyer_product_authority_v1(uuid,uuid) TO service_role;
REVOKE ALL ON FUNCTION public.decide_finance_second_approval_v1(uuid,boolean,text,text,text,text,uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.decide_finance_second_approval_v1(uuid,boolean,text,text,text,text,uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.get_finance_control_projection_v1(uuid,uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_finance_control_projection_v1(uuid,uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.release_finance_hold_v1(uuid,text,text,text,text,uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.release_finance_hold_v1(uuid,text,text,text,text,uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.reserve_rgs_stock(text,uuid,uuid,text,numeric,text,text,text,text,uuid,uuid,text,text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.reserve_rgs_stock(text,uuid,uuid,text,numeric,text,text,text,text,uuid,uuid,text,text) TO authenticated;
REVOKE ALL ON FUNCTION public.start_production_job(uuid,text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.start_production_job(uuid,text) TO authenticated;
