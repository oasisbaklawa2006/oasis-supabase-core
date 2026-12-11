-- OA-FIN-PAY-002 stage 2b: transactional receipt allocation and zero-auto-refund wallet variance posting.
-- A verified bank receipt is recognised once (UTR / bank identity, cross-rail deduplicated), allocated to the company's
-- open proforma invoices (customer-selected first, then oldest first) and posted through the EXISTING governed
-- authorities: record_order_payment_proof_v1 + verify_order_payment_v1 per allocation, record_wallet_entry_v1 for surplus.
-- order_payments stays the single canonical payment projection; no second balance table is created.
-- Excess and post-dispatch downward invoice variance become Oasis Wallet credit. There is no refund path here.
-- Mutating RPCs stay ungranted (held) pending activation review, like the rest of OA-FIN-PAY-002.
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

CREATE FUNCTION public.prevent_finance_receipt_rewrite_v1()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, public
AS $$
BEGIN
  RAISE EXCEPTION 'FINANCE_RECEIPT_IMMUTABLE' USING ERRCODE = '55000';
END;
$$;
REVOKE ALL ON FUNCTION public.prevent_finance_receipt_rewrite_v1() FROM PUBLIC, anon, authenticated, service_role;

CREATE TABLE public.finance_receipts (
  id uuid PRIMARY KEY,
  company_id uuid NOT NULL REFERENCES public.companies(id),
  bank_reference text NOT NULL CHECK (length(btrim(bank_reference)) BETWEEN 6 AND 64 AND bank_reference = btrim(bank_reference)),
  bank_reference_key text NOT NULL UNIQUE CHECK (bank_reference_key = lower(bank_reference)),
  amount_minor bigint NOT NULL CHECK (amount_minor BETWEEN 1 AND 9007199254740991),
  currency text NOT NULL DEFAULT 'INR' CHECK (currency = 'INR'),
  received_on date NOT NULL,
  proof_evidence_reference text NOT NULL CHECK (length(btrim(proof_evidence_reference)) BETWEEN 1 AND 240),
  verification_evidence_reference text NOT NULL CHECK (length(btrim(verification_evidence_reference)) BETWEEN 1 AND 240),
  selected_pi_ids uuid[] NOT NULL DEFAULT '{}',
  applied_minor bigint NOT NULL CHECK (applied_minor >= 0),
  wallet_credit_minor bigint NOT NULL CHECK (wallet_credit_minor >= 0),
  wallet_entry_id uuid REFERENCES public.wallet_transactions(id),
  -- Structural zero: no automatic refund of received money exists anywhere in this design.
  auto_refund_minor bigint NOT NULL DEFAULT 0 CHECK (auto_refund_minor = 0),
  request_key text NOT NULL CHECK (request_key ~ '^[A-Za-z0-9._-]{16,128}$'),
  posted_by uuid NOT NULL REFERENCES auth.users(id),
  posted_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  UNIQUE (company_id, request_key),
  CHECK (applied_minor + wallet_credit_minor = amount_minor),
  CHECK ((wallet_credit_minor > 0) = (wallet_entry_id IS NOT NULL))
);
ALTER TABLE public.finance_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.finance_receipts FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER finance_receipts_immutable BEFORE UPDATE OR DELETE ON public.finance_receipts
  FOR EACH ROW EXECUTE FUNCTION public.prevent_finance_receipt_rewrite_v1();

-- Match the cross-company original-bank-identity duplicate predicates.
CREATE INDEX order_payments_reference_identity_idx
  ON public.order_payments (split_part(lower(btrim(reference_no)), '#', 1))
  WHERE coalesce(status, '') <> 'rejected';
CREATE INDEX order_payments_verified_reference_identity_idx
  ON public.order_payments (split_part(lower(btrim(verified_reference)), '#', 1))
  WHERE coalesce(status, '') <> 'rejected';
CREATE INDEX finance_receipts_bank_identity_idx
  ON public.finance_receipts (split_part(bank_reference_key, '#', 1));

-- Replacement funding is immutable and does not create another allocation or wallet credit.
CREATE TABLE public.finance_receipt_recoveries (
  receipt_id uuid PRIMARY KEY REFERENCES public.finance_receipts(id),
  declaration_id uuid NOT NULL UNIQUE REFERENCES public.offline_collection_declarations(id),
  company_id uuid NOT NULL REFERENCES public.companies(id),
  bank_reference text NOT NULL CHECK (length(bank_reference) BETWEEN 6 AND 64 AND bank_reference=btrim(bank_reference)),
  bank_reference_key text NOT NULL UNIQUE CHECK (bank_reference_key=split_part(lower(bank_reference),'#',1) AND length(bank_reference_key)>=6 AND NOT starts_with(bank_reference_key,'oa-alloc-')),
  amount_minor bigint NOT NULL CHECK (amount_minor BETWEEN 1 AND 9007199254740991),
  received_on date NOT NULL,
  reason text NOT NULL CHECK (length(btrim(reason)) BETWEEN 1 AND 512),
  evidence_reference text NOT NULL CHECK (length(btrim(evidence_reference)) BETWEEN 1 AND 256),
  request_key text NOT NULL CHECK (request_key ~ '^[A-Za-z0-9._-]{16,128}$'),
  verified_by uuid NOT NULL REFERENCES auth.users(id),
  verified_at timestamptz NOT NULL DEFAULT statement_timestamp()
);
ALTER TABLE public.finance_receipt_recoveries ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.finance_receipt_recoveries FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER finance_receipt_recoveries_immutable BEFORE UPDATE OR DELETE ON public.finance_receipt_recoveries
  FOR EACH ROW EXECUTE FUNCTION public.prevent_finance_receipt_rewrite_v1();

CREATE TABLE public.finance_receipt_allocations (
  receipt_id uuid NOT NULL REFERENCES public.finance_receipts(id),
  line_no integer NOT NULL CHECK (line_no > 0),
  order_id uuid NOT NULL REFERENCES public.orders(id),
  proforma_invoice_id uuid NOT NULL REFERENCES public.sales_order_proforma_invoices(id),
  payment_id uuid NOT NULL UNIQUE REFERENCES public.order_payments(id),
  allocated_minor bigint NOT NULL CHECK (allocated_minor > 0),
  basis text NOT NULL CHECK (basis IN ('selected','fifo')),
  PRIMARY KEY (receipt_id, line_no)
);
ALTER TABLE public.finance_receipt_allocations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.finance_receipt_allocations FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER finance_receipt_allocations_immutable BEFORE UPDATE OR DELETE ON public.finance_receipt_allocations
  FOR EACH ROW EXECUTE FUNCTION public.prevent_finance_receipt_rewrite_v1();

-- One credit per issued final invoice: the amount already paid or applied above the final gross total, moved to wallet.
CREATE TABLE public.final_invoice_variance_credits (
  final_invoice_id uuid PRIMARY KEY REFERENCES public.final_invoices(id),
  company_id uuid NOT NULL REFERENCES public.companies(id),
  proforma_invoice_id uuid NOT NULL REFERENCES public.sales_order_proforma_invoices(id),
  amount_minor bigint NOT NULL CHECK (amount_minor > 0),
  wallet_entry_id uuid NOT NULL UNIQUE REFERENCES public.wallet_transactions(id),
  request_key text NOT NULL CHECK (request_key ~ '^[A-Za-z0-9._-]{16,128}$'),
  credited_by uuid NOT NULL REFERENCES auth.users(id),
  credited_at timestamptz NOT NULL DEFAULT statement_timestamp()
);
CREATE INDEX final_invoice_variance_credits_pi_idx ON public.final_invoice_variance_credits (proforma_invoice_id);
ALTER TABLE public.final_invoice_variance_credits ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.final_invoice_variance_credits FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER final_invoice_variance_credits_immutable BEFORE UPDATE OR DELETE ON public.final_invoice_variance_credits
  FOR EACH ROW EXECUTE FUNCTION public.prevent_finance_receipt_rewrite_v1();

-- Payment facts: coverage is net of any surplus already moved to wallet, so the same money is never counted twice.
-- Identical to the previous definition when no variance credit exists. Every consumer (settlement, clearance, closure
-- projection, buyer projections, gateway) reads verified_total from here.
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
  v_wallet_variance := public.invoice_variance_from_wallet_v1(v_verified, 0, v_moved);
  v_verified := public.invoice_cash_coverage_net_v1(v_verified, 0, v_moved);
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
    'variance_moved_from_wallet', v_wallet_variance,
    'remaining_commercial_amount', greatest(0,
      coalesce((v_pi.frozen_commercial_snapshot ->> 'sales_order_value')::numeric, 0) - v_verified),
    'payments', v_rows,
    'payment_facts_only', true
  );
END;
$$;

-- Coverage arithmetic shared by every reader and writer. Reversed receipts reduce verified cash only. Variance already
-- moved to wallet is taken from verified cash first and, when cash cannot carry it, from applied wallet, so a variance
-- credit is netted out of effective coverage exactly once whichever funded the invoice (bank, wallet or both).
CREATE FUNCTION public.invoice_cash_coverage_net_v1(p_cash numeric, p_reversed numeric, p_moved numeric)
RETURNS numeric LANGUAGE sql IMMUTABLE SET search_path = pg_catalog
AS $$ SELECT greatest(0, greatest(0, coalesce(p_cash, 0) - coalesce(p_reversed, 0)) - coalesce(p_moved, 0)); $$;
REVOKE ALL ON FUNCTION public.invoice_cash_coverage_net_v1(numeric, numeric, numeric) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.invoice_variance_from_wallet_v1(p_cash numeric, p_reversed numeric, p_moved numeric)
RETURNS numeric LANGUAGE sql IMMUTABLE SET search_path = pg_catalog
AS $$ SELECT greatest(0, coalesce(p_moved, 0) - greatest(0, coalesce(p_cash, 0) - coalesce(p_reversed, 0))); $$;
REVOKE ALL ON FUNCTION public.invoice_variance_from_wallet_v1(numeric, numeric, numeric) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.invoice_wallet_coverage_net_v1(p_cash numeric, p_reversed numeric, p_moved numeric, p_wallet numeric)
RETURNS numeric LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, public
AS $$ SELECT greatest(0, coalesce(p_wallet, 0) - public.invoice_variance_from_wallet_v1(p_cash, p_reversed, p_moved)); $$;
REVOKE ALL ON FUNCTION public.invoice_wallet_coverage_net_v1(numeric, numeric, numeric, numeric) FROM PUBLIC, anon, authenticated, service_role;

-- Open balance of one proforma invoice in paise: the final gross total when a final invoice is issued, otherwise the
-- frozen commercial value, less verified coverage (net of variance moved to wallet) and wallet already applied to it.
-- Internal helper; the callers hold the locks.
CREATE FUNCTION public.get_pi_open_balance_minor_v1(p_pi_id uuid)
RETURNS bigint LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public
AS $$
DECLARE
  v_pi public.sales_order_proforma_invoices%rowtype; v_target numeric; v_verified numeric; v_moved numeric; v_wallet numeric;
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
  SELECT coalesce(sum(amount), 0) INTO v_wallet FROM public.wallet_transactions
   WHERE order_id = v_pi.order_id AND proforma_invoice_id = p_pi_id
     AND commercial_version_id = v_pi.commercial_version_id AND direction = 'debit';
  RETURN greatest(0, round((v_target - public.invoice_cash_coverage_net_v1(v_verified, 0, v_moved)
    - public.invoice_wallet_coverage_net_v1(v_verified, 0, v_moved, v_wallet)) * 100))::bigint;
END;
$$;
REVOKE ALL ON FUNCTION public.get_pi_open_balance_minor_v1(uuid) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.finance_receipt_result_v1(p_receipt_id uuid, p_already_applied boolean)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public
AS $$
  SELECT jsonb_build_object(
    'receipt_id', r.id, 'amount_minor', r.amount_minor, 'applied_minor', r.applied_minor,
    'wallet_credit_minor', r.wallet_credit_minor, 'auto_refund_minor', r.auto_refund_minor,
    'already_applied', p_already_applied,
    'allocations', coalesce((SELECT jsonb_agg(jsonb_build_object(
        'line_no', a.line_no, 'order_id', a.order_id, 'proforma_invoice_id', a.proforma_invoice_id,
        'payment_id', a.payment_id, 'allocated_minor', a.allocated_minor, 'basis', a.basis) ORDER BY a.line_no)
      FROM public.finance_receipt_allocations a WHERE a.receipt_id = r.id), '[]'::jsonb))
  FROM public.finance_receipts r WHERE r.id = p_receipt_id;
$$;
REVOKE ALL ON FUNCTION public.finance_receipt_result_v1(uuid, boolean) FROM PUBLIC, anon, authenticated, service_role;

-- Finance posts one verified bank receipt. Underpayment reduces the open balances and never blocks recording;
-- any excess becomes wallet credit; nothing is refunded. Atomic: any failure rolls the whole receipt back.
CREATE FUNCTION public.post_finance_receipt_v1(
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
REVOKE ALL ON FUNCTION public.post_finance_receipt_v1(uuid,text,bigint,date,text,text,uuid[],text) FROM PUBLIC, anon, authenticated, service_role;
-- Held: not granted until activation review.

-- After dispatch, the issued final invoice can be lower than what was paid or applied. The exact surplus moves to
-- wallet once; coverage is reduced by the same amount (see get_order_payment_facts_v1) so value is conserved.
CREATE FUNCTION public.credit_final_invoice_variance_v1(p_final_invoice_id uuid, p_idempotency_key text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_actor uuid := auth.uid(); v_role text; v_invoice public.final_invoices%ROWTYPE; v_existing public.final_invoice_variance_credits%ROWTYPE;
  v_verified numeric; v_moved numeric; v_wallet numeric; v_surplus bigint; v_entry uuid;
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
  SELECT coalesce(sum(amount), 0) INTO v_wallet FROM public.wallet_transactions
   WHERE order_id = v_invoice.order_id AND proforma_invoice_id = v_invoice.proforma_invoice_id
     AND commercial_version_id = v_invoice.commercial_version_id AND direction = 'debit';
  v_surplus := round((public.invoice_cash_coverage_net_v1(v_verified, 0, v_moved)
    + public.invoice_wallet_coverage_net_v1(v_verified, 0, v_moved, v_wallet) - v_invoice.gross_total) * 100)::bigint;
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
REVOKE ALL ON FUNCTION public.credit_final_invoice_variance_v1(uuid,text) FROM PUBLIC, anon, authenticated, service_role;
-- Held: not granted until activation review.

CREATE FUNCTION public.list_finance_receipts_v1(p_company_id uuid)
RETURNS TABLE(receipt_id uuid, bank_reference text, amount_minor bigint, applied_minor bigint, wallet_credit_minor bigint,
              received_on date, posted_at timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_actor uuid := auth.uid(); v_role text;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','FINANCE_EXEC','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'FINANCE_RECEIPT_FINANCE_REQUIRED' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY SELECT r.id, r.bank_reference, r.amount_minor, r.applied_minor, r.wallet_credit_minor, r.received_on, r.posted_at
    FROM public.finance_receipts r WHERE r.company_id = p_company_id ORDER BY r.posted_at DESC, r.id LIMIT 100;
END;
$$;
REVOKE ALL ON FUNCTION public.list_finance_receipts_v1(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.list_finance_receipts_v1(uuid) TO authenticated;

-- Existing governed verification participates in the same bank-identity lock.
CREATE OR REPLACE FUNCTION public.verify_order_payment_v1(
  p_payment_id uuid,
  p_verified_amount numeric,
  p_verified_reference text,
  p_verification_evidence_reference text,
  p_reason text,
  p_correlation_id text,
  p_idempotency_key text,
  p_actor_id uuid DEFAULT auth.uid()
) RETURNS TABLE(payment_id uuid, status text, already_verified boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_actor uuid := coalesce(p_actor_id, auth.uid());
  v_payment public.order_payments%rowtype;
  v_existing public.order_payment_authority_idempotency%rowtype;
  v_fingerprint text;
  v_verified_ref text;
  v_bank_key text;
  v_bank_keys text[];
  v_company_id uuid;
  v_scope uuid;
  v_response jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS DISTINCT FROM auth.uid()
     OR NOT public.is_internal_staff(v_actor) THEN
    RAISE EXCEPTION 'ORDER_PAYMENT_FINANCE_ACTOR_REQUIRED' USING ERRCODE = '42501';
  END IF;
  PERFORM public.assert_order_transition_role('finance_review');
  IF NOT public.has_step_up_auth() THEN
    RAISE EXCEPTION 'ORDER_PAYMENT_AAL2_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_payment_id IS NULL OR p_verified_amount IS NULL OR p_verified_amount <= 0
     OR nullif(btrim(p_verification_evidence_reference), '') IS NULL
     OR nullif(btrim(p_correlation_id), '') IS NULL
     OR nullif(btrim(p_idempotency_key), '') IS NULL THEN
    RAISE EXCEPTION 'ORDER_PAYMENT_VERIFICATION_EVIDENCE_REQUIRED' USING ERRCODE = 'P0001';
  END IF;
  -- Receipt allocation holds company eligibility before reading PI balances.
  -- Take the identical lock before any payment row/reference lock, including
  -- when the receipt writer calls this verifier recursively in its transaction.
  SELECT company_id INTO v_company_id FROM public.order_payments WHERE id=p_payment_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'ORDER_PAYMENT_NOT_FOUND' USING ERRCODE='P0001'; END IF;
  -- Historical staff-recorded orders may have no company. Binding and Finance
  -- authorization still apply; only the nonexistent company lock is omitted.
  IF v_company_id IS NOT NULL THEN
    PERFORM public.lock_finance_dispatch_eligibility_company_v1(v_company_id);
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('order-payment-verify:' || p_payment_id::text, 0));
  SELECT * INTO v_payment FROM public.order_payments WHERE id = p_payment_id FOR UPDATE;
  IF NOT FOUND OR v_payment.company_id IS DISTINCT FROM v_company_id THEN RAISE EXCEPTION 'ORDER_PAYMENT_NOT_FOUND' USING ERRCODE = 'P0001'; END IF;
  PERFORM public.assert_order_payment_binding_v1(v_payment.order_id, v_payment.proforma_invoice_id, v_payment.commercial_version_id);
  v_fingerprint := encode(extensions.digest(
    jsonb_build_object('operation', 'VERIFY', 'payment_id', p_payment_id,
      'verified_amount', p_verified_amount, 'verified_reference', p_verified_reference,
      'verification_evidence_reference', p_verification_evidence_reference,
      'reason', p_reason, 'correlation_id', p_correlation_id)::text,
    'sha256'), 'hex');
  SELECT * INTO v_existing FROM public.order_payment_authority_idempotency
   WHERE idempotency_key = btrim(p_idempotency_key) FOR UPDATE;
  IF FOUND THEN
    IF v_existing.actor_id IS DISTINCT FROM v_actor THEN
      RAISE EXCEPTION 'ORDER_PAYMENT_IDEMPOTENCY_ACTOR_CONFLICT' USING ERRCODE = '42501';
    END IF;
    IF v_existing.request_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION 'ORDER_PAYMENT_IDEMPOTENCY_KEY_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN QUERY SELECT v_existing.payment_id, (v_existing.response ->> 'status')::text, true;
    RETURN;
  END IF;
  IF v_payment.status <> 'uploaded' THEN
    RAISE EXCEPTION 'ORDER_PAYMENT_NOT_PENDING_VERIFICATION' USING ERRCODE = '55000';
  END IF;
  v_verified_ref := nullif(btrim(p_verified_reference), '');
  -- Share the original bank-identity lock with receipt posting. This prevents a
  -- legacy verification from recognizing the same money after a receipt is
  -- posted (or racing the receipt's duplicate check). Allocation references
  -- generated by post_finance_receipt_v1 are separate from the original UTR.
  -- Check BOTH identities; a different verified reference cannot hide a
  -- submitted reference already recognized by the receipt authority.
  SELECT array_agg(DISTINCT split_part(k, '#', 1) ORDER BY split_part(k, '#', 1)) INTO v_bank_keys
    FROM unnest(ARRAY[lower(nullif(btrim(v_payment.reference_no),'')),lower(v_verified_ref)]) AS refs(k)
   WHERE k IS NOT NULL AND split_part(k, '#', 1) <> '';
  FOREACH v_bank_key IN ARRAY coalesce(v_bank_keys,ARRAY[]::text[]) LOOP
    PERFORM pg_advisory_xact_lock(hashtextextended('finance-receipt-reference:' || v_bank_key, 0));
    IF EXISTS (SELECT 1 FROM public.finance_receipts r WHERE split_part(r.bank_reference_key, '#', 1) = v_bank_key)
       OR EXISTS (SELECT 1 FROM public.finance_receipt_recoveries r WHERE r.bank_reference_key = v_bank_key) THEN
      RAISE EXCEPTION 'FINANCE_RECEIPT_DUPLICATE_REFERENCE' USING ERRCODE = '23505';
    END IF;
  END LOOP;
  IF v_verified_ref IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended('order-payment-verified-reference:' || lower(v_verified_ref), 0));
    IF EXISTS (
      SELECT 1 FROM public.order_payments p
       WHERE p.id <> p_payment_id AND p.status = 'verified'
         AND lower(btrim(coalesce(p.verified_reference, p.reference_no))) = lower(v_verified_ref)
    ) THEN
      RAISE EXCEPTION 'ORDER_PAYMENT_VERIFIED_REFERENCE_CONFLICT' USING ERRCODE = '23505';
    END IF;
  END IF;
  INSERT INTO public.order_payment_authority_scopes(
    backend_pid, transaction_id, operation, payment_id, actor_id
  ) VALUES (pg_backend_pid(), txid_current(), 'VERIFY', p_payment_id, v_actor)
  RETURNING scope_id INTO v_scope;
  UPDATE public.order_payments SET
    status = 'verified', verified_amount = round(p_verified_amount, 2),
    verified_reference = v_verified_ref,
    verification_evidence_reference = btrim(p_verification_evidence_reference),
    verified_by = v_actor, verified_at = statement_timestamp(),
    rejection_reason = null, rejected_by = null, rejected_at = null
   WHERE id = p_payment_id;
  INSERT INTO public.order_payment_authority_audit(
    payment_id, order_id, proforma_invoice_id, commercial_version_id, action,
    prior_status, new_status, submitted_amount, verified_amount, currency,
    actor_id, actor_role, reason, source_channel, source_reference,
    correlation_id, idempotency_key, metadata
  ) VALUES (
    p_payment_id, v_payment.order_id, v_payment.proforma_invoice_id,
    v_payment.commercial_version_id, 'VERIFIED', 'uploaded', 'verified',
    v_payment.amount, round(p_verified_amount, 2), v_payment.currency, v_actor,
    coalesce(upper(public.get_user_role(v_actor)), 'UNKNOWN'), nullif(btrim(p_reason), ''),
    v_payment.source_channel, v_payment.source_reference, btrim(p_correlation_id),
    btrim(p_idempotency_key), jsonb_build_object('verified_reference', p_verified_reference,
      'payment_release_mutated', false)
  );
  v_response := jsonb_build_object('payment_id', p_payment_id, 'status', 'verified',
    'verified_amount', round(p_verified_amount, 2));
  INSERT INTO public.order_payment_authority_idempotency(
    idempotency_key, operation, payment_id, request_fingerprint, actor_id, response
  ) VALUES (btrim(p_idempotency_key), 'VERIFY', p_payment_id, v_fingerprint, v_actor, v_response);
  DELETE FROM public.order_payment_authority_scopes WHERE scope_id = v_scope;
  RETURN QUERY SELECT p_payment_id, 'verified'::text, false;
END;
$$;

