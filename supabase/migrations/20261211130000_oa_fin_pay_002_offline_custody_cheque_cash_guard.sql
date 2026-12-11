-- OA-FIN-PAY-002 stage 2c: offline collection custody, cheque realization / dishonour reversal and an atomic
-- cross-channel INR 2,00,000 cash guardrail. Additive over 20261211110000.
-- Declarations stay immutable evidence. Custody, review and clearance live in an append-only workflow beside them.
-- Money only ever moves through the existing governed authorities: post_finance_receipt_v1 (itself built on
-- record/verify payment) and record_wallet_entry_v1. A verified payment has no governed reversal, so a dishonour is
-- recorded as a reversal that nets the receipt out of coverage in get_order_payment_facts_v1; payments are not rewritten.
-- Mutating RPCs stay ungranted (held) pending activation review, like the rest of OA-FIN-PAY-002.
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

-- Receipt posting now skips proforma invoices of cancelled or void orders (order status is free text, so match
-- case-insensitively on the known spellings). A selected invoice of a cancelled order is refused.
CREATE OR REPLACE FUNCTION public.post_finance_receipt_v1(
  p_company_id uuid, p_bank_reference text, p_amount_minor bigint, p_received_on date,
  p_proof_evidence_reference text, p_verification_evidence_reference text,
  p_selected_pi_ids uuid[], p_idempotency_key text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_actor uuid := auth.uid(); v_role text;
  v_ref text := btrim(p_bank_reference); v_key text := lower(btrim(p_bank_reference));
  v_proof text := btrim(p_proof_evidence_reference); v_ver text := btrim(p_verification_evidence_reference);
  v_selected uuid[] := coalesce(p_selected_pi_ids, '{}'::uuid[]); v_selected_sorted uuid[];
  v_receipt_id uuid := gen_random_uuid(); v_existing public.finance_receipts%ROWTYPE;
  v_remaining bigint := p_amount_minor; v_open bigint; v_apply bigint; v_applied bigint := 0; v_line integer := 0;
  v_found_selected integer := 0; v_is_selected boolean; v_type text; v_pay uuid; v_wallet_entry uuid;
  v_allocation_ref text;
  v_corr text := 'finance-receipt:' || v_receipt_id::text; v_pi record;
  v_lines jsonb[] := '{}';
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL THEN RAISE EXCEPTION 'FINANCE_RECEIPT_ACTOR_REQUIRED' USING ERRCODE = '42501'; END IF;
  IF p_company_id IS NULL OR v_ref IS NULL OR length(v_ref) NOT BETWEEN 6 AND 64 OR starts_with(v_key, 'oa-alloc-') OR split_part(v_key, '#', 1) = ''
     OR p_amount_minor IS NULL OR p_amount_minor NOT BETWEEN 1 AND 9007199254740991
     OR p_received_on IS NULL OR p_received_on > current_date + 1
     OR v_proof IS NULL OR length(v_proof) NOT BETWEEN 1 AND 200 OR v_ver IS NULL OR length(v_ver) NOT BETWEEN 1 AND 240
     OR p_idempotency_key IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9._-]{16,128}$'
     OR cardinality(v_selected) > 50 OR array_position(v_selected, NULL) IS NOT NULL
     OR cardinality(v_selected) <> (SELECT count(DISTINCT x) FROM unnest(v_selected) x) THEN
    RAISE EXCEPTION 'FINANCE_RECEIPT_EVIDENCE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  SELECT coalesce(array_agg(x ORDER BY x), '{}') INTO v_selected_sorted FROM unnest(v_selected) x;
  PERFORM 1 FROM public.companies WHERE id = p_company_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'FINANCE_RECEIPT_COMPANY_NOT_FOUND' USING ERRCODE = 'P0002'; END IF;
  -- Company eligibility precedes wallet and receipt identity locks.
  PERFORM public.lock_finance_dispatch_eligibility_company_v1(p_company_id);
  -- Same lock the wallet authority takes, so receipts and wallet movements serialise per company.
  PERFORM pg_advisory_xact_lock(hashtextextended('wallet-company:' || p_company_id::text, 0));
  PERFORM pg_advisory_xact_lock(hashtextextended('finance-receipt-reference:' || split_part(v_key, '#', 1), 0));
  SELECT * INTO v_existing FROM public.finance_receipts WHERE company_id = p_company_id AND request_key = p_idempotency_key;
  IF FOUND THEN
    IF v_existing.posted_by IS DISTINCT FROM v_actor OR v_existing.bank_reference_key IS DISTINCT FROM v_key
       OR v_existing.amount_minor IS DISTINCT FROM p_amount_minor OR v_existing.received_on IS DISTINCT FROM p_received_on
       OR v_existing.proof_evidence_reference IS DISTINCT FROM v_proof
       OR v_existing.verification_evidence_reference IS DISTINCT FROM v_ver
       OR v_existing.selected_pi_ids IS DISTINCT FROM v_selected_sorted THEN
      RAISE EXCEPTION 'FINANCE_RECEIPT_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN public.finance_receipt_result_v1(v_existing.id, true);
  END IF;
  -- Each original bank receipt is recognised once, across every rail that carries a bank reference, whether the
  -- payment recorded it as its proof reference or as its Finance-verified bank reference.
  IF EXISTS (SELECT 1 FROM public.finance_receipts r WHERE split_part(r.bank_reference_key, '#', 1) = split_part(v_key, '#', 1))
     OR EXISTS (SELECT 1 FROM public.finance_receipt_recoveries r WHERE r.bank_reference_key = split_part(v_key, '#', 1))
     OR EXISTS (SELECT 1 FROM public.order_payments p
                 WHERE coalesce(p.status, '') <> 'rejected'
                   AND (split_part(lower(btrim(p.reference_no)), '#', 1) = split_part(v_key, '#', 1)
                        OR split_part(lower(btrim(p.verified_reference)), '#', 1) = split_part(v_key, '#', 1))) THEN
    RAISE EXCEPTION 'FINANCE_RECEIPT_DUPLICATE_REFERENCE' USING ERRCODE = '23505';
  END IF;
  -- Customer-selected invoices first, then oldest first; ties break on id. Rows are locked in that same order.
  FOR v_pi IN
    SELECT i.id AS pi_id, i.order_id, i.commercial_version_id, (i.id = ANY (v_selected)) AS is_selected
      FROM public.sales_order_proforma_invoices i JOIN public.orders o ON o.id = i.order_id
     WHERE o.company_id = p_company_id AND i.status IN ('READY_FOR_ISSUE','ISSUED')
       AND lower(coalesce(o.status, '')) NOT IN ('cancelled','canceled','void','voided')
     ORDER BY (i.id = ANY (v_selected)) DESC, i.created_at, i.id
       FOR UPDATE OF i
  LOOP
    v_is_selected := v_pi.is_selected;
    IF v_is_selected THEN v_found_selected := v_found_selected + 1; END IF;
    CONTINUE WHEN v_remaining = 0;
    v_open := public.get_pi_open_balance_minor_v1(v_pi.pi_id);
    CONTINUE WHEN v_open <= 0;
    v_apply := least(v_remaining, v_open);
    v_line := v_line + 1;
    v_type := CASE WHEN EXISTS (SELECT 1 FROM public.order_payments p WHERE p.proforma_invoice_id = v_pi.pi_id AND p.status = 'verified')
                     OR EXISTS (SELECT 1 FROM public.final_invoices f WHERE f.proforma_invoice_id = v_pi.pi_id AND f.status = 'ISSUED')
                   THEN 'balance' ELSE 'advance' END;
    -- The original bank identity is held by finance_receipts. Individual canonical
    -- payments carry a separate, server-generated allocation identity, not a suffixed UTR.
    v_allocation_ref := 'OA-ALLOC-' || v_receipt_id::text || '-' || v_line::text;
    -- Existing authorities do the recording and verification, with their own locks, evidence rules and AAL2 checks.
    SELECT r.payment_id INTO v_pay FROM public.record_order_payment_proof_v1(
      v_pi.order_id, v_pi.pi_id, v_pi.commercial_version_id, v_type, v_apply::numeric / 100, 'INR', 'BANK_TRANSFER',
      v_allocation_ref, NULL, v_proof || '#' || v_line::text, 'BANK_RECEIPT', v_receipt_id::text,
      v_corr, v_receipt_id::text || ':R' || v_line::text) r;
    PERFORM public.verify_order_payment_v1(v_pay, v_apply::numeric / 100, v_allocation_ref, v_ver,
      'Finance-posted verified bank receipt', v_corr, v_receipt_id::text || ':V' || v_line::text);
    v_lines := v_lines || jsonb_build_object('line_no', v_line, 'order_id', v_pi.order_id, 'pi_id', v_pi.pi_id,
      'payment_id', v_pay, 'allocated_minor', v_apply, 'basis', CASE WHEN v_is_selected THEN 'selected' ELSE 'fifo' END);
    v_remaining := v_remaining - v_apply;
    v_applied := v_applied + v_apply;
  END LOOP;
  IF v_found_selected <> cardinality(v_selected) THEN
    RAISE EXCEPTION 'FINANCE_RECEIPT_SELECTED_INVOICE_INVALID' USING ERRCODE = '22023';
  END IF;
  -- Whatever is left after every open balance is covered is wallet credit. It is never paid out automatically.
  IF v_remaining > 0 THEN
    SELECT w.entry_id INTO STRICT v_wallet_entry FROM public.record_wallet_entry_v1(
      p_company_id, 'credit', v_remaining::numeric / 100, 'INR', NULL, NULL, NULL,
      'RECEIPT_EXCESS', v_receipt_id::text, 'Verified receipt excess credited to Oasis Wallet',
      v_corr, 'receipt-wallet:' || v_receipt_id::text, v_actor) w;
  END IF;
  INSERT INTO public.finance_receipts(id, company_id, bank_reference, bank_reference_key, amount_minor, received_on,
    proof_evidence_reference, verification_evidence_reference, selected_pi_ids, applied_minor, wallet_credit_minor,
    wallet_entry_id, request_key, posted_by)
  VALUES (v_receipt_id, p_company_id, v_ref, v_key, p_amount_minor, p_received_on, v_proof, v_ver, v_selected_sorted,
    v_applied, v_remaining, v_wallet_entry, p_idempotency_key, v_actor);
  INSERT INTO public.finance_receipt_allocations(receipt_id, line_no, order_id, proforma_invoice_id, payment_id, allocated_minor, basis)
  SELECT v_receipt_id, (l ->> 'line_no')::integer, (l ->> 'order_id')::uuid, (l ->> 'pi_id')::uuid,
         (l ->> 'payment_id')::uuid, (l ->> 'allocated_minor')::bigint, l ->> 'basis'
    FROM unnest(v_lines) AS l;
  RETURN public.finance_receipt_result_v1(v_receipt_id, false);
END;
$$;


CREATE TABLE public.finance_receipt_reversals (
  receipt_id uuid PRIMARY KEY REFERENCES public.finance_receipts(id),
  company_id uuid NOT NULL REFERENCES public.companies(id),
  cause text NOT NULL CHECK (cause = 'cheque_dishonour'),
  declaration_id uuid NOT NULL UNIQUE REFERENCES public.offline_collection_declarations(id),
  applied_minor bigint NOT NULL CHECK (applied_minor >= 0),
  wallet_reversed_minor bigint NOT NULL CHECK (wallet_reversed_minor >= 0),
  wallet_entry_id uuid REFERENCES public.wallet_transactions(id),
  reason text NOT NULL CHECK (length(btrim(reason)) BETWEEN 1 AND 512),
  evidence_reference text NOT NULL CHECK (length(btrim(evidence_reference)) BETWEEN 1 AND 256),
  reversed_by uuid NOT NULL REFERENCES auth.users(id),
  reversed_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  CHECK ((wallet_reversed_minor > 0) = (wallet_entry_id IS NOT NULL))
);
ALTER TABLE public.finance_receipt_reversals ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.finance_receipt_reversals FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER finance_receipt_reversals_immutable BEFORE UPDATE OR DELETE ON public.finance_receipt_reversals
  FOR EACH ROW EXECUTE FUNCTION public.prevent_finance_receipt_rewrite_v1();

-- An immutable cheque failure invalidates the specific existing grants it
-- funded. A later grant needs independently re-established coverage.
CREATE TABLE public.finance_dispatch_cheque_invalidations (
  clearance_event_id uuid NOT NULL REFERENCES public.finance_clearance_events(id),
  receipt_id uuid NOT NULL REFERENCES public.finance_receipts(id),
  declaration_id uuid NOT NULL REFERENCES public.offline_collection_declarations(id),
  recorded_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  PRIMARY KEY(clearance_event_id,receipt_id)
);
ALTER TABLE public.finance_dispatch_cheque_invalidations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.finance_dispatch_cheque_invalidations FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER finance_dispatch_cheque_invalidations_immutable BEFORE UPDATE OR DELETE ON public.finance_dispatch_cheque_invalidations
  FOR EACH ROW EXECUTE FUNCTION public.prevent_finance_receipt_rewrite_v1();

CREATE TABLE public.finance_receipt_reversal_lines (
  receipt_id uuid NOT NULL REFERENCES public.finance_receipt_reversals(receipt_id),
  line_no integer NOT NULL CHECK (line_no > 0),
  proforma_invoice_id uuid NOT NULL REFERENCES public.sales_order_proforma_invoices(id),
  amount_minor bigint NOT NULL CHECK (amount_minor > 0),
  PRIMARY KEY (receipt_id, line_no)
);
CREATE INDEX finance_receipt_reversal_lines_pi_idx ON public.finance_receipt_reversal_lines (proforma_invoice_id);
ALTER TABLE public.finance_receipt_reversal_lines ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.finance_receipt_reversal_lines FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER finance_receipt_reversal_lines_immutable BEFORE UPDATE OR DELETE ON public.finance_receipt_reversal_lines
  FOR EACH ROW EXECUTE FUNCTION public.prevent_finance_receipt_rewrite_v1();

-- Coverage is net of variance moved to wallet AND of receipts reversed by a cheque dishonour, so reopened
-- obligations are visible to settlement, clearance, closure and buyer projections without rewriting any payment.
CREATE OR REPLACE FUNCTION public.get_order_payment_facts_v1(p_pi_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_pi public.sales_order_proforma_invoices%rowtype;
  v_order public.orders%rowtype;
  v_verified numeric;
  v_moved numeric;
  v_reversed numeric;
  v_wallet_variance numeric;
  v_rows jsonb;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'ORDER_PAYMENT_AUTHENTICATION_REQUIRED' USING ERRCODE = '42501'; END IF;
  SELECT * INTO v_pi FROM public.sales_order_proforma_invoices WHERE id = p_pi_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'ORDER_PAYMENT_PI_NOT_FOUND' USING ERRCODE = 'P0001'; END IF;
  SELECT * INTO v_order FROM public.orders WHERE id = v_pi.order_id;
  IF NOT public.is_internal_staff(auth.uid())
     AND v_order.company_id IS DISTINCT FROM public.auth_buyer_company_id() THEN
    RAISE EXCEPTION 'ORDER_PAYMENT_COMPANY_MISMATCH' USING ERRCODE = '42501';
  END IF;
  PERFORM public.assert_order_payment_binding_v1(v_pi.order_id, v_pi.id, v_pi.commercial_version_id);
  SELECT coalesce(sum(verified_amount), 0) INTO v_verified
    FROM public.order_payments
   WHERE proforma_invoice_id = v_pi.id AND status = 'verified';
  SELECT coalesce(sum(vc.amount_minor), 0)::numeric / 100 INTO v_moved
    FROM public.final_invoice_variance_credits vc WHERE vc.proforma_invoice_id = v_pi.id;
  SELECT coalesce(sum(l.amount_minor), 0)::numeric / 100 INTO v_reversed
    FROM public.finance_receipt_reversal_lines l WHERE l.proforma_invoice_id = v_pi.id;
  v_wallet_variance := public.invoice_variance_from_wallet_v1(v_verified, v_reversed, v_moved);
  v_verified := public.invoice_cash_coverage_net_v1(v_verified, v_reversed, v_moved);
  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'payment_id', p.id, 'status', p.status, 'payment_type', p.payment_type,
    'submitted_amount', p.amount, 'verified_amount', p.verified_amount,
    'currency', p.currency, 'payment_mode', p.payment_mode,
    'external_reference', p.reference_no, 'source_channel', p.source_channel,
    'source_reference', p.source_reference, 'proof_received_at', p.proof_received_at,
    'verified_at', p.verified_at, 'rejected_at', p.rejected_at
  ) ORDER BY p.created_at, p.id), '[]'::jsonb) INTO v_rows
    FROM public.order_payments p WHERE p.proforma_invoice_id = v_pi.id;
  RETURN jsonb_build_object(
    'pi_id', v_pi.id,
    'order_id', v_pi.order_id,
    'commercial_version_id', v_pi.commercial_version_id,
    'commercial_version_number', v_pi.commercial_version_number,
    'commercial_value', (v_pi.frozen_commercial_snapshot ->> 'sales_order_value')::numeric,
    'verified_total', v_verified,
    'variance_moved_to_wallet', v_moved,
    'reversed_receipts', v_reversed,
    'variance_moved_from_wallet', v_wallet_variance,
    'remaining_commercial_amount', greatest(0,
      coalesce((v_pi.frozen_commercial_snapshot ->> 'sales_order_value')::numeric, 0) - v_verified),
    'payments', v_rows,
    'payment_facts_only', true
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_pi_open_balance_minor_v1(p_pi_id uuid)
RETURNS bigint LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public
AS $$
DECLARE
  v_pi public.sales_order_proforma_invoices%rowtype; v_target numeric; v_verified numeric; v_moved numeric; v_reversed numeric; v_wallet numeric;
BEGIN
  SELECT * INTO v_pi FROM public.sales_order_proforma_invoices WHERE id = p_pi_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'ORDER_PAYMENT_PI_NOT_FOUND' USING ERRCODE = 'P0001'; END IF;
  SELECT f.gross_total INTO v_target FROM public.final_invoices f
   WHERE f.proforma_invoice_id = p_pi_id AND f.status = 'ISSUED' ORDER BY f.created_at DESC, f.id LIMIT 1;
  v_target := coalesce(v_target, (v_pi.frozen_commercial_snapshot ->> 'sales_order_value')::numeric, 0);
  SELECT coalesce(sum(verified_amount), 0) INTO v_verified FROM public.order_payments
   WHERE proforma_invoice_id = p_pi_id AND status = 'verified';
  SELECT coalesce(sum(amount_minor), 0)::numeric / 100 INTO v_moved FROM public.final_invoice_variance_credits
   WHERE proforma_invoice_id = p_pi_id;
  SELECT coalesce(sum(amount_minor), 0)::numeric / 100 INTO v_reversed FROM public.finance_receipt_reversal_lines
   WHERE proforma_invoice_id = p_pi_id;
  SELECT coalesce(sum(amount), 0) INTO v_wallet FROM public.wallet_transactions
   WHERE order_id = v_pi.order_id AND proforma_invoice_id = p_pi_id
     AND commercial_version_id = v_pi.commercial_version_id AND direction = 'debit';
  RETURN greatest(0, round((v_target - public.invoice_cash_coverage_net_v1(v_verified, v_reversed, v_moved)
    - public.invoice_wallet_coverage_net_v1(v_verified, v_reversed, v_moved, v_wallet)) * 100))::bigint;
END;
$$;

CREATE OR REPLACE FUNCTION public.credit_final_invoice_variance_v1(p_final_invoice_id uuid, p_idempotency_key text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_actor uuid := auth.uid(); v_role text; v_invoice public.final_invoices%ROWTYPE; v_existing public.final_invoice_variance_credits%ROWTYPE;
  v_verified numeric; v_moved numeric; v_reversed numeric; v_wallet numeric; v_surplus bigint; v_entry uuid;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL THEN RAISE EXCEPTION 'FINAL_INVOICE_VARIANCE_ACTOR_REQUIRED' USING ERRCODE = '42501'; END IF;
  IF p_final_invoice_id IS NULL OR p_idempotency_key IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9._-]{16,128}$' THEN
    RAISE EXCEPTION 'FINAL_INVOICE_VARIANCE_EVIDENCE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_invoice FROM public.final_invoices WHERE id = p_final_invoice_id AND status = 'ISSUED';
  IF NOT FOUND THEN RAISE EXCEPTION 'FINAL_INVOICE_NOT_FOUND' USING ERRCODE = 'P0001'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('wallet-company:' || v_invoice.company_id::text, 0));
  SELECT * INTO v_existing FROM public.final_invoice_variance_credits WHERE final_invoice_id = p_final_invoice_id;
  IF FOUND THEN
    IF v_existing.request_key IS DISTINCT FROM p_idempotency_key OR v_existing.credited_by IS DISTINCT FROM v_actor THEN
      RAISE EXCEPTION 'FINAL_INVOICE_VARIANCE_ALREADY_CREDITED' USING ERRCODE = '23505';
    END IF;
    RETURN jsonb_build_object('final_invoice_id', p_final_invoice_id, 'wallet_credit_minor', v_existing.amount_minor,
      'auto_refund_minor', 0, 'already_applied', true);
  END IF;
  SELECT coalesce(sum(verified_amount), 0) INTO v_verified FROM public.order_payments
   WHERE proforma_invoice_id = v_invoice.proforma_invoice_id AND status = 'verified';
  SELECT coalesce(sum(amount_minor), 0)::numeric / 100 INTO v_moved FROM public.final_invoice_variance_credits
   WHERE proforma_invoice_id = v_invoice.proforma_invoice_id;
  SELECT coalesce(sum(amount_minor), 0)::numeric / 100 INTO v_reversed FROM public.finance_receipt_reversal_lines
   WHERE proforma_invoice_id = v_invoice.proforma_invoice_id;
  SELECT coalesce(sum(amount), 0) INTO v_wallet FROM public.wallet_transactions
   WHERE order_id = v_invoice.order_id AND proforma_invoice_id = v_invoice.proforma_invoice_id
     AND commercial_version_id = v_invoice.commercial_version_id AND direction = 'debit';
  v_surplus := round((public.invoice_cash_coverage_net_v1(v_verified, v_reversed, v_moved)
    + public.invoice_wallet_coverage_net_v1(v_verified, v_reversed, v_moved, v_wallet) - v_invoice.gross_total) * 100)::bigint;
  IF v_surplus <= 0 THEN RAISE EXCEPTION 'FINAL_INVOICE_NO_VARIANCE' USING ERRCODE = '55000'; END IF;
  SELECT w.entry_id INTO STRICT v_entry FROM public.record_wallet_entry_v1(
    v_invoice.company_id, 'credit', v_surplus::numeric / 100, 'INR', NULL, NULL, NULL,
    'FINAL_INVOICE_VARIANCE', p_final_invoice_id::text, 'Final invoice below amount paid; surplus credited to Oasis Wallet',
    'final-invoice-variance:' || p_final_invoice_id::text, 'final-variance:' || p_final_invoice_id::text, v_actor) w;
  INSERT INTO public.final_invoice_variance_credits(final_invoice_id, company_id, proforma_invoice_id, amount_minor, wallet_entry_id, request_key, credited_by)
  VALUES (p_final_invoice_id, v_invoice.company_id, v_invoice.proforma_invoice_id, v_surplus, v_entry, p_idempotency_key, v_actor);
  RETURN jsonb_build_object('final_invoice_id', p_final_invoice_id, 'wallet_credit_minor', v_surplus,
    'auto_refund_minor', 0, 'already_applied', false);
END;
$$;


CREATE TABLE public.offline_collection_workflow (
  declaration_id uuid PRIMARY KEY REFERENCES public.offline_collection_declarations(id),
  company_id uuid NOT NULL REFERENCES public.companies(id),
  state text NOT NULL DEFAULT 'declared' CHECK (state IN ('declared','custody_confirmed','posted','deposited','realized','dishonoured','dishonour_hold','cash_exception','rejected')),
  collected_by_staff_id uuid REFERENCES auth.users(id),
  payer_identity_key text CHECK (payer_identity_key IS NULL OR length(payer_identity_key) BETWEEN 6 AND 128),
  event_ref text CHECK (event_ref IS NULL OR length(event_ref) BETWEEN 3 AND 128),
  receipt_id uuid REFERENCES public.finance_receipts(id),
  updated_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  CHECK (state NOT IN ('posted','realized') OR receipt_id IS NOT NULL)
);
ALTER TABLE public.offline_collection_workflow ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.offline_collection_workflow FROM PUBLIC, anon, authenticated, service_role;

CREATE TABLE public.offline_collection_events (
  declaration_id uuid NOT NULL REFERENCES public.offline_collection_declarations(id),
  event_key text NOT NULL CHECK (event_key ~ '^[A-Za-z0-9._-]{16,128}$'),
  action text NOT NULL CHECK (action IN ('custody_confirm','post_cash','cash_blocked','reject','deposit','realize','dishonour','dishonour_hold','dishonour_reconciled')),
  state_after text NOT NULL,
  outcome jsonb NOT NULL DEFAULT '{}'::jsonb CHECK(jsonb_typeof(outcome)='object'),
  actor_id uuid NOT NULL REFERENCES auth.users(id),
  reason text NOT NULL CHECK (length(btrim(reason)) BETWEEN 1 AND 512),
  evidence_reference text NOT NULL CHECK (length(btrim(evidence_reference)) BETWEEN 1 AND 256),
  created_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  PRIMARY KEY (declaration_id, event_key)
);
ALTER TABLE public.offline_collection_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.offline_collection_events FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER offline_collection_events_immutable BEFORE UPDATE OR DELETE ON public.offline_collection_events
  FOR EACH ROW EXECUTE FUNCTION public.prevent_finance_receipt_rewrite_v1();

CREATE FUNCTION public.guard_offline_collection_workflow_v1()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, public
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_WORKFLOW_DELETE_DENIED' USING ERRCODE = '55000'; END IF;
  IF TG_OP = 'INSERT' THEN
    IF NEW.state <> 'declared' THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_TRANSITION_DENIED' USING ERRCODE = '55000'; END IF;
    RETURN NEW;
  END IF;
  IF NEW.declaration_id IS DISTINCT FROM OLD.declaration_id OR NEW.company_id IS DISTINCT FROM OLD.company_id THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_IDENTITY_IMMUTABLE' USING ERRCODE = '55000';
  END IF;
  -- Collector custody and the posted receipt are facts, never rewritten once set.
  IF OLD.collected_by_staff_id IS NOT NULL AND NEW.collected_by_staff_id IS DISTINCT FROM OLD.collected_by_staff_id THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_CUSTODY_IMMUTABLE' USING ERRCODE = '55000';
  END IF;
  IF OLD.receipt_id IS NOT NULL AND NEW.receipt_id IS DISTINCT FROM OLD.receipt_id THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_RECEIPT_IMMUTABLE' USING ERRCODE = '55000';
  END IF;
  IF NOT (
       (OLD.state = 'declared'          AND NEW.state IN ('custody_confirmed','posted','deposited','rejected','cash_exception'))
    OR (OLD.state = 'custody_confirmed' AND NEW.state IN ('posted','deposited','rejected','cash_exception'))
    OR (OLD.state = 'deposited'         AND NEW.state IN ('realized','dishonoured'))
    OR (OLD.state = 'realized'          AND NEW.state IN ('dishonoured','dishonour_hold'))
    OR (OLD.state = 'dishonour_hold'    AND NEW.state IN ('dishonoured','dishonour_hold'))
    OR (OLD.state = 'cash_exception'    AND NEW.state = 'rejected')) THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_TRANSITION_DENIED' USING ERRCODE = '55000';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.guard_offline_collection_workflow_v1() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER offline_collection_workflow_guard BEFORE INSERT OR UPDATE OR DELETE ON public.offline_collection_workflow
  FOR EACH ROW EXECUTE FUNCTION public.guard_offline_collection_workflow_v1();

-- Cross-channel statutory cash ledger. One row per cash declaration (branch deposit or in-hand), keyed by the legal
-- payer identity Finance supplies. A single entry can never reach the threshold; aggregates are checked under locks.
CREATE TABLE public.cash_collection_ledger (
  declaration_id uuid PRIMARY KEY REFERENCES public.offline_collection_declarations(id),
  company_id uuid NOT NULL REFERENCES public.companies(id),
  order_id uuid NOT NULL REFERENCES public.orders(id),
  payer_identity_key text NOT NULL CHECK (length(payer_identity_key) BETWEEN 6 AND 128 AND payer_identity_key = lower(btrim(payer_identity_key))),
  event_ref text CHECK (event_ref IS NULL OR length(event_ref) BETWEEN 3 AND 128),
  -- Finance must state whether the cash belongs to a linked event or to none; an unstated event is never treated as none.
  event_determination text NOT NULL CHECK (event_determination IN ('linked_event','no_event')),
  collected_on date NOT NULL,
  amount_minor bigint NOT NULL CHECK (amount_minor > 0 AND amount_minor < 20000000),
  state text NOT NULL DEFAULT 'reserved' CHECK (state IN ('reserved','received','released')),
  created_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  CHECK ((event_determination = 'linked_event') = (event_ref IS NOT NULL))
);
CREATE INDEX cash_collection_ledger_payer_day_idx ON public.cash_collection_ledger (payer_identity_key, collected_on);
CREATE INDEX cash_collection_ledger_order_idx ON public.cash_collection_ledger (order_id);
CREATE INDEX cash_collection_ledger_event_idx ON public.cash_collection_ledger (event_ref) WHERE event_ref IS NOT NULL;
ALTER TABLE public.cash_collection_ledger ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.cash_collection_ledger FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.guard_cash_collection_ledger_v1()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, public
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN RAISE EXCEPTION 'CASH_LEDGER_DELETE_DENIED' USING ERRCODE = '55000'; END IF;
  IF NEW.declaration_id IS DISTINCT FROM OLD.declaration_id OR NEW.company_id IS DISTINCT FROM OLD.company_id
     OR NEW.order_id IS DISTINCT FROM OLD.order_id OR NEW.payer_identity_key IS DISTINCT FROM OLD.payer_identity_key
     OR NEW.event_ref IS DISTINCT FROM OLD.event_ref OR NEW.event_determination IS DISTINCT FROM OLD.event_determination
     OR NEW.collected_on IS DISTINCT FROM OLD.collected_on
     OR NEW.amount_minor IS DISTINCT FROM OLD.amount_minor OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
    RAISE EXCEPTION 'CASH_LEDGER_IDENTITY_IMMUTABLE' USING ERRCODE = '55000';
  END IF;
  IF NOT (OLD.state = 'reserved' AND NEW.state IN ('received','released')) THEN
    RAISE EXCEPTION 'CASH_LEDGER_TRANSITION_DENIED' USING ERRCODE = '55000';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.guard_cash_collection_ledger_v1() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER cash_collection_ledger_guard BEFORE UPDATE OR DELETE ON public.cash_collection_ledger
  FOR EACH ROW EXECUTE FUNCTION public.guard_cash_collection_ledger_v1();

-- Private proof ownership: the proof must be an existing object in the private offline-collection-proofs bucket,
-- under the company's own folder, uploaded by the person who declared it. Fails closed when anything is absent.
-- (Creating the bucket and its upload policies is a separate reviewed storage change; this is the enforcement check.)
CREATE FUNCTION public.offline_collection_proof_owned_v1(p_company_id uuid, p_declared_by uuid, p_evidence_reference text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, storage
AS $$
  SELECT EXISTS (
    SELECT 1 FROM storage.objects o
     WHERE o.bucket_id = 'offline-collection-proofs'
       AND o.name = btrim(p_evidence_reference)
       AND split_part(o.name, '/', 1) = p_company_id::text
       AND o.owner_id = p_declared_by::text);
$$;
REVOKE ALL ON FUNCTION public.offline_collection_proof_owned_v1(uuid, uuid, text) FROM PUBLIC, anon, authenticated, service_role;

-- Idempotent replay of a prior event; NULL when the key is new. Internal.
CREATE FUNCTION public.offline_collection_replay_v1(
  p_declaration_id uuid, p_event_key text, p_action text, p_actor uuid, p_reason text, p_evidence text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public
AS $$
DECLARE v_prior public.offline_collection_events%ROWTYPE; v_state text;
BEGIN
  SELECT * INTO v_prior FROM public.offline_collection_events WHERE declaration_id = p_declaration_id AND event_key = p_event_key;
  IF NOT FOUND THEN RETURN NULL; END IF;
  IF v_prior.actor_id IS DISTINCT FROM p_actor OR v_prior.action IS DISTINCT FROM p_action
     OR v_prior.reason IS DISTINCT FROM btrim(p_reason) OR v_prior.evidence_reference IS DISTINCT FROM btrim(p_evidence) THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505';
  END IF;
  SELECT state INTO v_state FROM public.offline_collection_workflow WHERE declaration_id = p_declaration_id;
  RETURN v_prior.outcome || jsonb_build_object('declaration_id', p_declaration_id, 'state', v_state, 'event_state', v_prior.state_after, 'already_applied', true);
END;
$$;
REVOKE ALL ON FUNCTION public.offline_collection_replay_v1(uuid,text,text,uuid,text,text) FROM PUBLIC, anon, authenticated, service_role;

-- Move the workflow and append the event in one step. Internal; the trigger enforces the transition table.
CREATE FUNCTION public.offline_collection_move_v1(
  p_declaration_id uuid, p_to text, p_action text, p_actor uuid, p_reason text, p_evidence text, p_event_key text,
  p_collector uuid DEFAULT NULL, p_payer text DEFAULT NULL, p_event_ref text DEFAULT NULL, p_receipt uuid DEFAULT NULL,
  p_outcome jsonb DEFAULT '{}'::jsonb)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public
AS $$
BEGIN
  UPDATE public.offline_collection_workflow
     SET state = p_to, collected_by_staff_id = coalesce(p_collector, collected_by_staff_id),
         payer_identity_key = coalesce(p_payer, payer_identity_key), event_ref = coalesce(p_event_ref, event_ref),
         receipt_id = coalesce(p_receipt, receipt_id), updated_at = statement_timestamp()
   WHERE declaration_id = p_declaration_id;
  INSERT INTO public.offline_collection_events(declaration_id, event_key, action, state_after, actor_id, reason, evidence_reference,outcome)
  VALUES (p_declaration_id, p_event_key, p_action, p_to, p_actor, btrim(p_reason), btrim(p_evidence),p_outcome);
END;
$$;
REVOKE ALL ON FUNCTION public.offline_collection_move_v1(uuid,text,text,uuid,text,text,text,uuid,text,text,uuid,jsonb) FROM PUBLIC, anon, authenticated, service_role;

-- The collecting staff member confirms their OWN custody of cash or an instrument handed to them. The collector is
-- the authenticated caller, never a supplied identity, so it cannot be spoofed by the buyer or by another staff user.
CREATE FUNCTION public.confirm_offline_custody_v1(
  p_declaration_id uuid, p_reason text, p_evidence_reference text, p_event_key text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_actor uuid := auth.uid(); v_d public.offline_collection_declarations%ROWTYPE; v_w public.offline_collection_workflow%ROWTYPE; v_replay jsonb;
BEGIN
  IF v_actor IS NULL OR NOT coalesce(public.is_internal_staff(v_actor), false) THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_COLLECTOR_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF NOT public.has_step_up_auth() THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_AAL2_REQUIRED' USING ERRCODE = '42501'; END IF;
  IF p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 512 OR p_evidence_reference IS NULL OR length(btrim(p_evidence_reference)) NOT BETWEEN 1 AND 256
     OR p_event_key IS NULL OR p_event_key !~ '^[A-Za-z0-9._-]{16,128}$' THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_EVIDENCE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_d FROM public.offline_collection_declarations WHERE id = p_declaration_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_NOT_FOUND' USING ERRCODE = 'P0002'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('offline-collection:' || p_declaration_id::text, 0));
  INSERT INTO public.offline_collection_workflow(declaration_id, company_id) VALUES (v_d.id, v_d.company_id) ON CONFLICT (declaration_id) DO NOTHING;
  SELECT * INTO v_w FROM public.offline_collection_workflow WHERE declaration_id = p_declaration_id FOR UPDATE;
  v_replay := public.offline_collection_replay_v1(p_declaration_id, p_event_key, 'custody_confirm', v_actor, p_reason, p_evidence_reference);
  IF v_replay IS NOT NULL THEN RETURN v_replay; END IF;
  IF v_d.mode NOT IN ('in_hand_cash','cheque_dd') THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_MODE_UNSUPPORTED' USING ERRCODE = '22023'; END IF;
  IF v_d.declared_by = v_actor THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_SELF_CUSTODY_DENIED' USING ERRCODE = '42501'; END IF;
  IF v_w.state <> 'declared' THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_TRANSITION_DENIED' USING ERRCODE = '55000'; END IF;
  PERFORM public.offline_collection_move_v1(p_declaration_id, 'custody_confirmed', 'custody_confirm', v_actor, p_reason, p_evidence_reference, p_event_key, v_actor);
  RETURN jsonb_build_object('declaration_id', p_declaration_id, 'state', 'custody_confirmed', 'collected_by_staff_id', v_actor, 'already_applied', false);
END;
$$;
REVOKE ALL ON FUNCTION public.confirm_offline_custody_v1(uuid,text,text,text) FROM PUBLIC, anon, authenticated, service_role;

-- Finance verifies (and for cash, reserves against the statutory ceiling and posts) or rejects a cash declaration.
CREATE FUNCTION public.review_offline_cash_v1(
  p_declaration_id uuid, p_action text, p_reason text, p_evidence_reference text, p_event_key text,
  p_payer_identity_key text DEFAULT NULL, p_event_ref text DEFAULT NULL,
  p_no_event_confirmed boolean DEFAULT false, p_bank_deposit_reference text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_actor uuid := auth.uid(); v_role text; v_d public.offline_collection_declarations%ROWTYPE; v_w public.offline_collection_workflow%ROWTYPE;
  v_replay jsonb; v_payer text := lower(btrim(p_payer_identity_key)); v_event text := nullif(lower(btrim(p_event_ref)), '');
  v_day date; v_review_at timestamptz; v_daily bigint; v_txn bigint; v_evt bigint; v_receipt jsonb; v_receipt_id uuid;
  v_deposit text := nullif(btrim(p_bank_deposit_reference), ''); v_bank_ref text;
  v_event_complete boolean;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_APPROVER_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_action IS NULL OR p_action NOT IN ('verify','reject') OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 512
     OR p_evidence_reference IS NULL OR length(btrim(p_evidence_reference)) NOT BETWEEN 1 AND 256
     OR p_event_key IS NULL OR p_event_key !~ '^[A-Za-z0-9._-]{16,128}$'
     OR (p_action = 'verify' AND (v_payer IS NULL OR length(v_payer) NOT BETWEEN 6 AND 128))
     OR (v_event IS NOT NULL AND length(v_event) NOT BETWEEN 3 AND 128)
     OR (v_deposit IS NOT NULL AND length(v_deposit) NOT BETWEEN 6 AND 64) THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_EVIDENCE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_d FROM public.offline_collection_declarations WHERE id = p_declaration_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_NOT_FOUND' USING ERRCODE = 'P0002'; END IF;
  IF v_d.mode NOT IN ('branch_cash','in_hand_cash') THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_MODE_UNSUPPORTED' USING ERRCODE = '22023'; END IF;
  PERFORM public.lock_finance_dispatch_eligibility_company_v1(v_d.company_id);
  PERFORM pg_advisory_xact_lock(hashtextextended('wallet-company:' || v_d.company_id::text, 0));
  PERFORM pg_advisory_xact_lock(hashtextextended('offline-collection:' || p_declaration_id::text, 0));
  INSERT INTO public.offline_collection_workflow(declaration_id, company_id) VALUES (v_d.id, v_d.company_id) ON CONFLICT (declaration_id) DO NOTHING;
  SELECT * INTO v_w FROM public.offline_collection_workflow WHERE declaration_id = p_declaration_id FOR UPDATE;
  v_replay := public.offline_collection_replay_v1(p_declaration_id, p_event_key,
    CASE WHEN p_action = 'verify' AND EXISTS (SELECT 1 FROM public.offline_collection_events e
      WHERE e.declaration_id = p_declaration_id AND e.event_key = p_event_key AND e.action = 'cash_blocked')
      THEN 'cash_blocked' WHEN p_action = 'verify' THEN 'post_cash' ELSE 'reject' END,
    v_actor, p_reason, p_evidence_reference);
  IF v_replay IS NOT NULL THEN
    IF p_action = 'verify' AND (v_replay->>'cash_reference_key') IS DISTINCT FROM lower(v_deposit) THEN
      RAISE EXCEPTION 'OFFLINE_COLLECTION_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN v_replay - 'cash_reference_key';
  END IF;
  -- Review is independent of both the declarer and the collecting staff member.
  IF v_d.declared_by = v_actor OR v_w.collected_by_staff_id = v_actor THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_INDEPENDENT_REVIEW_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_action = 'reject' THEN
    IF v_w.state NOT IN ('declared','custody_confirmed','cash_exception') THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_TRANSITION_DENIED' USING ERRCODE = '55000'; END IF;
    PERFORM public.offline_collection_move_v1(p_declaration_id, 'rejected', 'reject', v_actor, p_reason, p_evidence_reference, p_event_key);
    RETURN jsonb_build_object('declaration_id', p_declaration_id, 'state', 'rejected', 'already_applied', false);
  END IF;
  IF v_w.state NOT IN ('declared','custody_confirmed') THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_TRANSITION_DENIED' USING ERRCODE = '55000'; END IF;
  -- Collector custody is required for cash handed to staff; a branch deposit is proven by the bank slip instead.
  IF v_d.mode = 'in_hand_cash' AND (v_w.state <> 'custody_confirmed' OR v_w.collected_by_staff_id IS NULL
       OR NOT coalesce(public.is_internal_staff(v_w.collected_by_staff_id), false)) THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_CUSTODY_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF NOT public.offline_collection_proof_owned_v1(v_d.company_id, v_d.declared_by, v_d.evidence_reference) THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_PROOF_NOT_OWNED' USING ERRCODE = '42501';
  END IF;
  -- Unknown/contradictory event determination must be recorded as an exception,
  -- not posted or treated as zero event exposure. Finance must resolve evidence
  -- through the governed exception queue before any new declaration is posted.
  v_event_complete := (v_event IS NOT NULL) <> coalesce(p_no_event_confirmed, false);
  IF NOT v_event_complete THEN
    PERFORM public.offline_collection_move_v1(p_declaration_id, 'cash_exception', 'cash_blocked',
      v_actor, p_reason, p_evidence_reference, p_event_key, NULL, v_payer, v_event,
      p_outcome=>jsonb_build_object('blocked',true,'hold_reason','OFFLINE_COLLECTION_EVENT_DETERMINATION_REQUIRED','cash_reference_key',lower(v_deposit)));
    RETURN jsonb_build_object('declaration_id', p_declaration_id, 'state', 'cash_exception',
      'blocked', true, 'hold_reason', 'OFFLINE_COLLECTION_EVENT_DETERMINATION_REQUIRED', 'already_applied', false);
  END IF;
  -- For both rails use the actual Finance-verified collection identity,
  -- not a buyer declaration UUID. The existing reference parameter represents
  -- the deposit identity for branch cash and the counter/handover identity
  -- for in-hand cash. Never reserve a reference at declaration time.
  IF v_deposit IS NULL THEN
    IF v_d.mode='branch_cash' THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_DEPOSIT_REFERENCE_REQUIRED' USING ERRCODE='22023'; END IF;
    RAISE EXCEPTION 'OFFLINE_COLLECTION_HANDOVER_REFERENCE_REQUIRED' USING ERRCODE='22023';
  END IF;
  IF v_d.mode='in_hand_cash' AND EXISTS (
    SELECT 1 FROM public.offline_collection_workflow w
    JOIN public.offline_collection_declarations d ON d.id=w.declaration_id
    WHERE w.company_id=v_d.company_id AND d.id<>v_d.id
      AND d.mode='in_hand_cash' AND w.state='posted'
      AND d.evidence_reference=v_d.evidence_reference
  ) THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_DUPLICATE_HANDOVER_PROOF' USING ERRCODE='23505'; END IF;
  v_bank_ref := v_deposit;
  -- Atomic cross-channel guard: transaction, payer then event in fixed order.
  -- Transaction scope is the order, independent of the number of payers.
  PERFORM pg_advisory_xact_lock(hashtextextended('cash-transaction:' || v_d.order_id::text, 0));
  PERFORM pg_advisory_xact_lock(hashtextextended('cash-payer:' || v_payer, 0));
  IF v_event IS NOT NULL THEN PERFORM pg_advisory_xact_lock(hashtextextended('cash-event:' || v_event, 0)); END IF;
  -- Conservative activation policy: Finance verifies the dated bank slip or
  -- cashbook/handover evidence in this approval. Never let a buyer backdate
  -- the statutory payer/day bucket. Historical and future-dated declarations
  -- require governed exception handling, not re-dating or normal posting.
  v_review_at := clock_timestamp();
  v_day := (v_review_at AT TIME ZONE 'Asia/Kolkata')::date;
  IF (v_d.declared_occurred_at AT TIME ZONE 'Asia/Kolkata')::date IS DISTINCT FROM v_day
     OR v_d.declared_occurred_at > v_review_at THEN
    PERFORM public.offline_collection_move_v1(p_declaration_id, 'cash_exception', 'cash_blocked',
      v_actor, p_reason, p_evidence_reference, p_event_key, NULL, v_payer, v_event,
      p_outcome=>jsonb_build_object('blocked',true,'hold_reason','OFFLINE_COLLECTION_DATE_VERIFICATION_REQUIRED',
        'cash_reference_key',lower(v_deposit),'declared_occurred_at',v_d.declared_occurred_at,'reviewed_on',v_day));
    RETURN jsonb_build_object('declaration_id',p_declaration_id,'state','cash_exception',
      'blocked',true,'hold_reason','OFFLINE_COLLECTION_DATE_VERIFICATION_REQUIRED','already_applied',false);
  END IF;
  SELECT coalesce(sum(amount_minor), 0) INTO v_daily FROM public.cash_collection_ledger
   WHERE payer_identity_key = v_payer AND collected_on = v_day AND state IN ('reserved','received');
  SELECT coalesce(sum(amount_minor), 0) INTO v_txn FROM public.cash_collection_ledger
   WHERE order_id = v_d.order_id AND state IN ('reserved','received');
  SELECT CASE WHEN v_event IS NULL THEN 0 ELSE coalesce((SELECT sum(amount_minor) FROM public.cash_collection_ledger
          WHERE event_ref = v_event AND state IN ('reserved','received')), 0) END INTO v_evt;
  IF NOT public.cash_aggregate_eligible_minor_v1(v_d.amount_minor, v_daily, v_txn, v_evt, v_event_complete) THEN
    -- A breach is recorded in the exception queue, not concealed and not accepted.
    PERFORM public.offline_collection_move_v1(p_declaration_id, 'cash_exception', 'cash_blocked', v_actor, p_reason, p_evidence_reference, p_event_key, NULL, v_payer, v_event,
      p_outcome=>jsonb_build_object('blocked',true,'cash_reference_key',lower(v_deposit)));
    RETURN jsonb_build_object('declaration_id', p_declaration_id, 'state', 'cash_exception', 'blocked', true, 'already_applied', false);
  END IF;
  INSERT INTO public.cash_collection_ledger(declaration_id, company_id, order_id, payer_identity_key, event_ref, event_determination, collected_on, amount_minor)
  VALUES (v_d.id, v_d.company_id, v_d.order_id, v_payer, v_event, CASE WHEN v_event IS NULL THEN 'no_event' ELSE 'linked_event' END, v_day, v_d.amount_minor);
  v_receipt := public.post_finance_receipt_v1(v_d.company_id, v_bank_ref, v_d.amount_minor, v_day,
    'declaration:' || v_d.id::text, btrim(p_evidence_reference), ARRAY[v_d.pi_id], 'offline-cash-' || v_d.id::text);
  v_receipt_id := (v_receipt ->> 'receipt_id')::uuid;
  UPDATE public.cash_collection_ledger SET state = 'received' WHERE declaration_id = v_d.id;
  PERFORM public.offline_collection_move_v1(p_declaration_id, 'posted', 'post_cash', v_actor, p_reason, p_evidence_reference, p_event_key, NULL, v_payer, v_event, v_receipt_id,
    p_outcome=>jsonb_build_object('receipt_id',v_receipt_id,'cash_reference_key',lower(v_deposit),'verified_collected_on',v_day));
  RETURN jsonb_build_object('declaration_id', p_declaration_id, 'state', 'posted', 'receipt_id', v_receipt_id, 'already_applied', false);
END;
$$;
REVOKE ALL ON FUNCTION public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text) FROM PUBLIC, anon, authenticated, service_role;

-- Finance records that a cheque / demand draft was deposited at the bank. Cheques are never cash.
CREATE FUNCTION public.mark_offline_cheque_deposited_v1(p_declaration_id uuid, p_evidence_reference text, p_event_key text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_actor uuid := auth.uid(); v_role text; v_d public.offline_collection_declarations%ROWTYPE; v_w public.offline_collection_workflow%ROWTYPE; v_replay jsonb;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','FINANCE_EXEC','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_FINANCE_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_evidence_reference IS NULL OR length(btrim(p_evidence_reference)) NOT BETWEEN 1 AND 256 OR p_event_key IS NULL OR p_event_key !~ '^[A-Za-z0-9._-]{16,128}$' THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_EVIDENCE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_d FROM public.offline_collection_declarations WHERE id = p_declaration_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_NOT_FOUND' USING ERRCODE = 'P0002'; END IF;
  IF v_d.mode <> 'cheque_dd' THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_MODE_UNSUPPORTED' USING ERRCODE = '22023'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('offline-collection:' || p_declaration_id::text, 0));
  INSERT INTO public.offline_collection_workflow(declaration_id, company_id) VALUES (v_d.id, v_d.company_id) ON CONFLICT (declaration_id) DO NOTHING;
  SELECT * INTO v_w FROM public.offline_collection_workflow WHERE declaration_id = p_declaration_id FOR UPDATE;
  v_replay := public.offline_collection_replay_v1(p_declaration_id, p_event_key, 'deposit', v_actor, 'Cheque or demand draft deposited', p_evidence_reference);
  IF v_replay IS NOT NULL THEN RETURN v_replay; END IF;
  IF v_d.declared_by = v_actor OR v_w.collected_by_staff_id = v_actor THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_INDEPENDENT_REVIEW_REQUIRED' USING ERRCODE = '42501'; END IF;
  IF v_w.state NOT IN ('declared','custody_confirmed') THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_TRANSITION_DENIED' USING ERRCODE = '55000'; END IF;
  IF NOT public.offline_collection_proof_owned_v1(v_d.company_id, v_d.declared_by, v_d.evidence_reference) THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_PROOF_NOT_OWNED' USING ERRCODE = '42501';
  END IF;
  PERFORM public.offline_collection_move_v1(p_declaration_id, 'deposited', 'deposit', v_actor, 'Cheque or demand draft deposited', p_evidence_reference, p_event_key);
  RETURN jsonb_build_object('declaration_id', p_declaration_id, 'state', 'deposited', 'already_applied', false);
END;
$$;
REVOKE ALL ON FUNCTION public.mark_offline_cheque_deposited_v1(uuid,text,text) FROM PUBLIC, anon, authenticated, service_role;

-- Cleared funds: promote the cheque to a governed receipt through post_finance_receipt_v1 (selected = the declared invoice).
CREATE FUNCTION public.realize_offline_cheque_v1(
  p_declaration_id uuid, p_bank_reference text, p_cleared_on date, p_clearing_evidence_reference text, p_event_key text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_actor uuid := auth.uid(); v_role text; v_d public.offline_collection_declarations%ROWTYPE; v_w public.offline_collection_workflow%ROWTYPE; v_replay jsonb; v_receipt jsonb; v_receipt_id uuid;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_APPROVER_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_bank_reference IS NULL OR length(btrim(p_bank_reference)) NOT BETWEEN 6 AND 64 OR p_cleared_on IS NULL
     OR p_clearing_evidence_reference IS NULL OR length(btrim(p_clearing_evidence_reference)) NOT BETWEEN 1 AND 240
     OR p_event_key IS NULL OR p_event_key !~ '^[A-Za-z0-9._-]{16,128}$' THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_EVIDENCE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_d FROM public.offline_collection_declarations WHERE id = p_declaration_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_NOT_FOUND' USING ERRCODE = 'P0002'; END IF;
  IF v_d.mode <> 'cheque_dd' THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_MODE_UNSUPPORTED' USING ERRCODE = '22023'; END IF;
  PERFORM public.lock_finance_dispatch_eligibility_company_v1(v_d.company_id);
  PERFORM pg_advisory_xact_lock(hashtextextended('wallet-company:' || v_d.company_id::text, 0));
  PERFORM pg_advisory_xact_lock(hashtextextended('offline-collection:' || p_declaration_id::text, 0));
  INSERT INTO public.offline_collection_workflow(declaration_id, company_id) VALUES (v_d.id, v_d.company_id) ON CONFLICT (declaration_id) DO NOTHING;
  SELECT * INTO v_w FROM public.offline_collection_workflow WHERE declaration_id = p_declaration_id FOR UPDATE;
  v_replay := public.offline_collection_replay_v1(p_declaration_id, p_event_key, 'realize', v_actor, 'Cheque or demand draft realized', p_clearing_evidence_reference);
  IF v_replay IS NOT NULL THEN RETURN v_replay; END IF;
  IF v_d.declared_by = v_actor OR v_w.collected_by_staff_id = v_actor THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_INDEPENDENT_REVIEW_REQUIRED' USING ERRCODE = '42501'; END IF;
  IF v_w.state <> 'deposited' THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_TRANSITION_DENIED' USING ERRCODE = '55000'; END IF;
  v_receipt := public.post_finance_receipt_v1(v_d.company_id, btrim(p_bank_reference), v_d.amount_minor, p_cleared_on,
    'declaration:' || v_d.id::text, btrim(p_clearing_evidence_reference), ARRAY[v_d.pi_id], 'offline-cheque-' || v_d.id::text);
  v_receipt_id := (v_receipt ->> 'receipt_id')::uuid;
  PERFORM public.offline_collection_move_v1(p_declaration_id, 'realized', 'realize', v_actor, 'Cheque or demand draft realized', p_clearing_evidence_reference, p_event_key, NULL, NULL, NULL, v_receipt_id,
    p_outcome=>jsonb_build_object('receipt_id',v_receipt_id));
  RETURN jsonb_build_object('declaration_id', p_declaration_id, 'state', 'realized', 'receipt_id', v_receipt_id, 'already_applied', false);
END;
$$;
REVOKE ALL ON FUNCTION public.realize_offline_cheque_v1(uuid,text,date,text,text) FROM PUBLIC, anon, authenticated, service_role;

-- A bounced cheque. Before realization nothing was posted, so only the state changes. After realization the receipt's
-- allocations are reversed out of coverage and any wallet surplus is debited back, all or nothing. If the wallet
-- funds were already committed or a variance was already moved, nothing is reversed and a hold is recorded instead.
CREATE FUNCTION public.dishonour_offline_cheque_v1(p_declaration_id uuid, p_reason text, p_evidence_reference text, p_event_key text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_actor uuid := auth.uid(); v_role text; v_d public.offline_collection_declarations%ROWTYPE; v_w public.offline_collection_workflow%ROWTYPE;
  v_replay jsonb; v_receipt public.finance_receipts%ROWTYPE; v_hold text; v_entry uuid;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_APPROVER_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 512 OR p_evidence_reference IS NULL OR length(btrim(p_evidence_reference)) NOT BETWEEN 1 AND 256
     OR p_event_key IS NULL OR p_event_key !~ '^[A-Za-z0-9._-]{16,128}$' THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_EVIDENCE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_d FROM public.offline_collection_declarations WHERE id = p_declaration_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_NOT_FOUND' USING ERRCODE = 'P0002'; END IF;
  IF v_d.mode <> 'cheque_dd' THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_MODE_UNSUPPORTED' USING ERRCODE = '22023'; END IF;
  -- A reversal reopens receivables, so it serialises with dispatch clearance and credit reservation for the company
  -- first. Cash posting and cheque realization use the same company -> wallet -> offline
  -- lock order, including before their calls to post_finance_receipt_v1.
  PERFORM public.lock_finance_dispatch_eligibility_company_v1(v_d.company_id);
  PERFORM pg_advisory_xact_lock(hashtextextended('wallet-company:' || v_d.company_id::text, 0));
  PERFORM pg_advisory_xact_lock(hashtextextended('offline-collection:' || p_declaration_id::text, 0));
  INSERT INTO public.offline_collection_workflow(declaration_id, company_id) VALUES (v_d.id, v_d.company_id) ON CONFLICT (declaration_id) DO NOTHING;
  SELECT * INTO v_w FROM public.offline_collection_workflow WHERE declaration_id = p_declaration_id FOR UPDATE;
  v_replay := public.offline_collection_replay_v1(p_declaration_id, p_event_key,
    CASE WHEN EXISTS (SELECT 1 FROM public.offline_collection_events e
      WHERE e.declaration_id=p_declaration_id AND e.event_key=p_event_key AND e.action='dishonour_hold')
      THEN 'dishonour_hold' ELSE 'dishonour' END, v_actor, p_reason, p_evidence_reference);
  IF EXISTS(SELECT 1 FROM public.finance_receipt_recoveries r WHERE r.declaration_id=p_declaration_id) THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_ALREADY_RECONCILED' USING ERRCODE='55000';
  END IF;
  IF v_replay IS NOT NULL THEN RETURN v_replay; END IF;
  IF v_w.state NOT IN ('deposited','realized','dishonour_hold') THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_TRANSITION_DENIED' USING ERRCODE = '55000'; END IF;
  IF v_w.state = 'deposited' THEN
    PERFORM public.offline_collection_move_v1(p_declaration_id, 'dishonoured', 'dishonour', v_actor, p_reason, p_evidence_reference, p_event_key,
      p_outcome=>jsonb_build_object('reversed',false));
    RETURN jsonb_build_object('declaration_id', p_declaration_id, 'state', 'dishonoured', 'reversed', false, 'already_applied', false);
  END IF;
  SELECT * INTO STRICT v_receipt FROM public.finance_receipts WHERE id = v_w.receipt_id AND company_id=v_d.company_id FOR UPDATE;
  -- Invalidate affected existing grants even if a reversal must be held.
  -- If surplus entered the fungible company wallet, conservatively invalidate
  -- all current company grants; wallet provenance cannot identify one order.
  INSERT INTO public.finance_dispatch_cheque_invalidations(clearance_event_id,receipt_id,declaration_id)
  SELECT e.id,v_receipt.id,v_d.id FROM public.finance_clearance_events e
   WHERE e.company_id=v_d.company_id AND e.clearance_type='DISPATCH' AND e.decision='GRANTED'
     AND (v_receipt.wallet_credit_minor>0 OR EXISTS(
       SELECT 1 FROM public.finance_receipt_allocations a
       WHERE a.receipt_id=v_receipt.id AND a.order_id=e.order_id))
     AND NOT EXISTS(SELECT 1 FROM public.finance_clearance_events newer
       WHERE newer.order_id=e.order_id AND newer.clearance_type='DISPATCH'
         AND (newer.created_at,newer.id)>(e.created_at,e.id))
  ON CONFLICT DO NOTHING;
  IF EXISTS (SELECT 1 FROM public.final_invoice_variance_credits vc
              JOIN public.finance_receipt_allocations a ON a.proforma_invoice_id = vc.proforma_invoice_id
             WHERE a.receipt_id = v_receipt.id) THEN
    v_hold := 'VARIANCE_ALREADY_CREDITED';
  ELSIF v_receipt.wallet_credit_minor > 0
        AND public.get_wallet_balance_v1(v_receipt.company_id) * 100 < v_receipt.wallet_credit_minor::numeric THEN
    -- The hold follows the funds, not the existence of a later withdrawal. A reserved or paid withdrawal has already
    -- debited the wallet, so committed funds show up as an insufficient balance; a withdrawal that used unrelated
    -- funds leaves enough balance and no longer blocks. Once Finance restores the balance, a fresh request resolves it.
    v_hold := 'WALLET_FUNDS_COMMITTED';
  END IF;
  IF v_hold IS NOT NULL THEN
    PERFORM public.offline_collection_move_v1(p_declaration_id, 'dishonour_hold', 'dishonour_hold', v_actor, p_reason, p_evidence_reference, p_event_key,
      p_outcome=>jsonb_build_object('reversed',false,'hold_reason',v_hold));
    RETURN jsonb_build_object('declaration_id', p_declaration_id, 'state', 'dishonour_hold', 'reversed', false, 'hold_reason', v_hold, 'already_applied', false);
  END IF;
  IF v_receipt.wallet_credit_minor > 0 THEN
    SELECT w.entry_id INTO STRICT v_entry FROM public.record_wallet_entry_v1(
      v_receipt.company_id, 'debit', v_receipt.wallet_credit_minor::numeric / 100, 'INR', NULL, NULL, NULL,
      'CHEQUE_DISHONOUR_REVERSAL', v_receipt.id::text, 'Dishonoured cheque: receipt excess credit reversed',
      'cheque-dishonour:' || p_declaration_id::text, 'cheque-dishonour-wallet:' || p_declaration_id::text, v_actor) w;
  END IF;
  INSERT INTO public.finance_receipt_reversals(receipt_id, company_id, cause, declaration_id, applied_minor, wallet_reversed_minor,
    wallet_entry_id, reason, evidence_reference, reversed_by)
  VALUES (v_receipt.id, v_receipt.company_id, 'cheque_dishonour', p_declaration_id, v_receipt.applied_minor,
    v_receipt.wallet_credit_minor, v_entry, btrim(p_reason), btrim(p_evidence_reference), v_actor);
  INSERT INTO public.finance_receipt_reversal_lines(receipt_id, line_no, proforma_invoice_id, amount_minor)
  SELECT a.receipt_id, a.line_no, a.proforma_invoice_id, a.allocated_minor
    FROM public.finance_receipt_allocations a WHERE a.receipt_id = v_receipt.id;
  PERFORM public.offline_collection_move_v1(p_declaration_id, 'dishonoured', 'dishonour', v_actor, p_reason, p_evidence_reference, p_event_key,
    p_outcome=>jsonb_build_object('reversed',true,'reversed_applied_minor',v_receipt.applied_minor,'reversed_wallet_minor',v_receipt.wallet_credit_minor));
  RETURN jsonb_build_object('declaration_id', p_declaration_id, 'state', 'dishonoured', 'reversed', true,
    'reversed_applied_minor', v_receipt.applied_minor, 'reversed_wallet_minor', v_receipt.wallet_credit_minor, 'already_applied', false);
END;
$$;
REVOKE ALL ON FUNCTION public.dishonour_offline_cheque_v1(uuid,text,text,text) FROM PUBLIC, anon, authenticated, service_role;

-- A held receipt has not been reversed at all: its exact missing backing is
-- the original receipt amount, including both allocations and wallet surplus.
-- Only independently verified replacement bank funds can restore that backing.
-- No duplicate allocation/credit, variance rewrite or reactivation of old grants.
CREATE FUNCTION public.reconcile_dishonour_hold_v1(
  p_declaration_id uuid, p_bank_reference text, p_amount_minor bigint, p_received_on date,
  p_reason text, p_evidence_reference text, p_event_key text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_actor uuid := auth.uid(); v_role text; v_d public.offline_collection_declarations%ROWTYPE;
  v_w public.offline_collection_workflow%ROWTYPE; v_receipt public.finance_receipts%ROWTYPE;
  v_prior public.finance_receipt_recoveries%ROWTYPE; v_hold_actor uuid;
  v_ref text := btrim(p_bank_reference); v_key text := split_part(lower(btrim(p_bank_reference)),'#',1);
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor,'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_APPROVER_REQUIRED' USING ERRCODE='42501';
  END IF;
  IF v_ref IS NULL OR length(v_ref) NOT BETWEEN 6 AND 64 OR length(v_key)<6 OR starts_with(v_key,'oa-alloc-')
     OR p_amount_minor IS NULL OR p_amount_minor<=0 OR p_received_on IS NULL OR p_received_on>current_date
     OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 512
     OR p_evidence_reference IS NULL OR length(btrim(p_evidence_reference)) NOT BETWEEN 1 AND 256
     OR p_event_key IS NULL OR p_event_key !~ '^[A-Za-z0-9._-]{16,128}$' THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_EVIDENCE_REQUIRED' USING ERRCODE='22023';
  END IF;
  SELECT * INTO v_d FROM public.offline_collection_declarations WHERE id=p_declaration_id;
  IF NOT FOUND OR v_d.mode<>'cheque_dd' THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_NOT_FOUND' USING ERRCODE='P0002'; END IF;
  PERFORM public.lock_finance_dispatch_eligibility_company_v1(v_d.company_id);
  PERFORM pg_advisory_xact_lock(hashtextextended('wallet-company:' || v_d.company_id::text,0));
  PERFORM pg_advisory_xact_lock(hashtextextended('offline-collection:' || p_declaration_id::text,0));
  SELECT * INTO v_w FROM public.offline_collection_workflow WHERE declaration_id=p_declaration_id FOR UPDATE;
  IF NOT FOUND OR v_w.company_id IS DISTINCT FROM v_d.company_id OR v_w.receipt_id IS NULL THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_TRANSITION_DENIED' USING ERRCODE='55000';
  END IF;
  SELECT * INTO STRICT v_receipt FROM public.finance_receipts WHERE id=v_w.receipt_id AND company_id=v_d.company_id FOR UPDATE;
  SELECT * INTO v_prior FROM public.finance_receipt_recoveries WHERE declaration_id=p_declaration_id;
  IF FOUND THEN
    IF v_prior.verified_by IS DISTINCT FROM v_actor OR v_prior.request_key IS DISTINCT FROM p_event_key
       OR lower(v_prior.bank_reference) IS DISTINCT FROM lower(v_ref)
       OR v_prior.amount_minor IS DISTINCT FROM p_amount_minor OR v_prior.received_on IS DISTINCT FROM p_received_on
       OR v_prior.reason IS DISTINCT FROM btrim(p_reason) OR v_prior.evidence_reference IS DISTINCT FROM btrim(p_evidence_reference) THEN
      RAISE EXCEPTION 'OFFLINE_COLLECTION_IDEMPOTENCY_CONFLICT' USING ERRCODE='23505';
    END IF;
    RETURN jsonb_build_object('declaration_id',p_declaration_id,'state','dishonoured','reconciled',true,
      'receipt_id',v_receipt.id,'recovered_minor',v_prior.amount_minor,'already_applied',true);
  END IF;
  IF v_w.state<>'dishonour_hold' OR EXISTS(SELECT 1 FROM public.finance_receipt_reversals r WHERE r.receipt_id=v_receipt.id) THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_TRANSITION_DENIED' USING ERRCODE='55000';
  END IF;
  SELECT e.actor_id INTO v_hold_actor FROM public.offline_collection_events e
   WHERE e.declaration_id=p_declaration_id AND e.action='dishonour_hold' AND e.outcome->>'reversed'='false'
   ORDER BY e.created_at DESC,e.event_key DESC LIMIT 1;
  IF v_hold_actor IS NULL OR v_actor=v_hold_actor OR v_actor=v_d.declared_by
     OR v_actor=v_w.collected_by_staff_id OR v_actor=v_receipt.posted_by THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_INDEPENDENT_REVIEW_REQUIRED' USING ERRCODE='42501';
  END IF;
  IF p_amount_minor IS DISTINCT FROM v_receipt.amount_minor OR p_amount_minor IS DISTINCT FROM v_d.amount_minor
     OR p_received_on<v_receipt.received_on THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_FULL_REPLACEMENT_REQUIRED' USING ERRCODE='22023';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('finance-receipt-reference:' || v_key,0));
  IF EXISTS(SELECT 1 FROM public.finance_receipts r WHERE split_part(r.bank_reference_key,'#',1)=v_key)
     OR EXISTS(SELECT 1 FROM public.finance_receipt_recoveries r WHERE r.bank_reference_key=v_key)
     OR EXISTS(SELECT 1 FROM public.order_payments p WHERE coalesce(p.status,'')<>'rejected'
       AND (split_part(lower(btrim(p.reference_no)),'#',1)=v_key OR split_part(lower(btrim(p.verified_reference)),'#',1)=v_key)) THEN
    RAISE EXCEPTION 'FINANCE_RECEIPT_DUPLICATE_REFERENCE' USING ERRCODE='23505';
  END IF;
  INSERT INTO public.finance_receipt_recoveries(receipt_id,declaration_id,company_id,bank_reference,bank_reference_key,
    amount_minor,received_on,reason,evidence_reference,request_key,verified_by)
  VALUES(v_receipt.id,p_declaration_id,v_d.company_id,v_ref,v_key,p_amount_minor,p_received_on,
    btrim(p_reason),btrim(p_evidence_reference),p_event_key,v_actor);
  PERFORM public.offline_collection_move_v1(p_declaration_id,'dishonoured','dishonour_reconciled',
    v_actor,p_reason,p_evidence_reference,p_event_key,
    p_outcome=>jsonb_build_object('reconciled',true,'receipt_id',v_receipt.id,'recovered_minor',p_amount_minor));
  RETURN jsonb_build_object('declaration_id',p_declaration_id,'state','dishonoured','reconciled',true,
    'receipt_id',v_receipt.id,'recovered_minor',p_amount_minor,'already_applied',false);
END;
$$;
REVOKE ALL ON FUNCTION public.reconcile_dishonour_hold_v1(uuid,text,bigint,date,text,text,text) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.list_offline_collection_workflow_v1(p_company_id uuid)
RETURNS TABLE(declaration_id uuid, mode text, amount_minor bigint, state text, collected_by_staff_id uuid, receipt_id uuid, updated_at timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_actor uuid := auth.uid(); v_role text;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','FINANCE_EXEC','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'OFFLINE_COLLECTION_FINANCE_REQUIRED' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY SELECT d.id, d.mode, d.amount_minor, coalesce(w.state, 'declared'), w.collected_by_staff_id, w.receipt_id, coalesce(w.updated_at, d.created_at)
    FROM public.offline_collection_declarations d LEFT JOIN public.offline_collection_workflow w ON w.declaration_id = d.id
   WHERE d.company_id = p_company_id AND d.mode IN ('branch_cash','in_hand_cash','cheque_dd') ORDER BY d.created_at DESC, d.id LIMIT 100;
END;
$$;
REVOKE ALL ON FUNCTION public.list_offline_collection_workflow_v1(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.list_offline_collection_workflow_v1(uuid) TO authenticated;
