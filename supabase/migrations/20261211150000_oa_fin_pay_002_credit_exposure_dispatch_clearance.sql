-- OA-FIN-PAY-002 stage 2d: invoice due dates, atomic revolving credit exposure reservation and dispatch clearance
-- integration. Additive over 20261211130000.
-- Sanctioned credit funds clearance but is NEVER repayment: unpaid receivables are measured from verified cash
-- (net of reversals and variance already moved) and applied wallet only, so credit cannot mask an unpaid invoice.
-- The company limit is the sum of approved, unexpired long_term_limit credit requests. A reservation is taken for the
-- part of an invoice that approved credit carries through dispatch, under the same company lock dispatch clearance
-- uses, and is converted when clearance is granted. Overdue or unconfirmed-due-date receivables block new exposure
-- unless Finance records a governed exception. Enforcement is behind finance_credit_exposure_rollout (disabled by
-- default; nothing here can enable it). Mutating RPCs stay ungranted (held) pending activation review.
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

CREATE TABLE public.finance_credit_exposure_rollout (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  enabled boolean NOT NULL DEFAULT false
);
INSERT INTO public.finance_credit_exposure_rollout(singleton, enabled) VALUES (true, false);
ALTER TABLE public.finance_credit_exposure_rollout ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.finance_credit_exposure_rollout FROM PUBLIC, anon, authenticated, service_role;

-- An explicit credit term is sanctioned against the final invoice's exact
-- company and immutable commercial version. Evidence and the independent
-- approval are append-only. Later approved proposals are term amendments.
-- No automatic inference of tenure from credit expiry, free-text terms or
-- company defaults; both writers remain held.
CREATE TABLE public.final_invoice_credit_term_proposals (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 final_invoice_id uuid NOT NULL REFERENCES public.final_invoices(id),
 company_id uuid NOT NULL REFERENCES public.companies(id),
 commercial_version_id uuid NOT NULL REFERENCES public.sales_order_commercial_versions(id),
 version integer NOT NULL CHECK(version>0),
 credit_days integer NOT NULL CHECK(credit_days BETWEEN 0 AND 365),
 reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 512),
 evidence_reference text NOT NULL CHECK(length(btrim(evidence_reference)) BETWEEN 1 AND 256),
 proposed_by uuid NOT NULL REFERENCES auth.users(id),
 proposed_at timestamptz NOT NULL DEFAULT statement_timestamp(),
 request_key text NOT NULL CHECK(request_key ~ '^[A-Za-z0-9._-]{16,128} The current due date is the highest version.
CREATE TABLE public.final_invoice_due_dates (
  final_invoice_id uuid NOT NULL REFERENCES public.final_invoices(id),
  version integer NOT NULL CHECK (version > 0),
  company_id uuid NOT NULL REFERENCES public.companies(id),
  due_date date NOT NULL,
  basis text NOT NULL CHECK (basis IN ('credit_days','commercial_version')),
  credit_days integer CHECK (credit_days IS NULL OR credit_days BETWEEN 0 AND 365),
  sanction_id uuid NOT NULL REFERENCES public.final_invoice_credit_term_approvals(proposal_id),
  reason text NOT NULL CHECK (length(btrim(reason)) BETWEEN 1 AND 512),
  evidence_reference text NOT NULL CHECK (length(btrim(evidence_reference)) BETWEEN 1 AND 256),
  set_by uuid NOT NULL REFERENCES auth.users(id),
  set_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  request_key text NOT NULL CHECK (request_key ~ '^[A-Za-z0-9._-]{16,128}$'),
  PRIMARY KEY (final_invoice_id, version),
  UNIQUE (company_id, request_key),
  CHECK ((basis = 'credit_days') = (credit_days IS NOT NULL))
);
ALTER TABLE public.final_invoice_due_dates ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.final_invoice_due_dates FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER final_invoice_due_dates_immutable BEFORE UPDATE OR DELETE ON public.final_invoice_due_dates
  FOR EACH ROW EXECUTE FUNCTION public.prevent_finance_receipt_rewrite_v1();

-- A Finance exception that lets one reservation proceed despite overdue or unconfirmed receivables.
CREATE TABLE public.credit_policy_exceptions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id),
  final_invoice_id uuid NOT NULL REFERENCES public.final_invoices(id),
  kind text NOT NULL CHECK (kind = 'overdue_override'),
  reason text NOT NULL CHECK (length(btrim(reason)) BETWEEN 10 AND 512),
  evidence_reference text NOT NULL CHECK (length(btrim(evidence_reference)) BETWEEN 1 AND 256),
  granted_by uuid NOT NULL REFERENCES auth.users(id),
  granted_role text NOT NULL,
  granted_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  facts_snapshot jsonb NOT NULL
);
ALTER TABLE public.credit_policy_exceptions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.credit_policy_exceptions FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER credit_policy_exceptions_immutable BEFORE UPDATE OR DELETE ON public.credit_policy_exceptions
  FOR EACH ROW EXECUTE FUNCTION public.prevent_finance_receipt_rewrite_v1();

CREATE TABLE public.credit_exposure_reservations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id),
  final_invoice_id uuid NOT NULL REFERENCES public.final_invoices(id),
  order_id uuid NOT NULL REFERENCES public.orders(id),
  amount_minor bigint NOT NULL CHECK (amount_minor > 0),
  state text NOT NULL DEFAULT 'active' CHECK (state IN ('active','converted','released')),
  exception_id uuid REFERENCES public.credit_policy_exceptions(id),
  evidence_reference text NOT NULL CHECK (length(btrim(evidence_reference)) BETWEEN 1 AND 256),
  request_key text NOT NULL CHECK (request_key ~ '^[A-Za-z0-9._-]{16,128}$'),
  reserved_by uuid NOT NULL REFERENCES auth.users(id),
  reserved_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  -- The approved credit this reservation rests on can lapse. NULL means the underlying approval never expires.
  expires_at timestamptz,
  closed_by uuid REFERENCES auth.users(id),
  closed_at timestamptz,
  close_reason text,
  UNIQUE (company_id, request_key),
  CHECK ((state = 'active') = (closed_at IS NULL))
);
CREATE UNIQUE INDEX credit_exposure_reservations_one_active_uidx ON public.credit_exposure_reservations (final_invoice_id) WHERE state = 'active';
CREATE INDEX credit_exposure_reservations_company_idx ON public.credit_exposure_reservations (company_id, state);
ALTER TABLE public.credit_exposure_reservations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.credit_exposure_reservations FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.guard_credit_exposure_reservation_v1()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, public
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN RAISE EXCEPTION 'CREDIT_RESERVATION_DELETE_DENIED' USING ERRCODE = '55000'; END IF;
  IF NEW.id IS DISTINCT FROM OLD.id OR NEW.company_id IS DISTINCT FROM OLD.company_id OR NEW.final_invoice_id IS DISTINCT FROM OLD.final_invoice_id
     OR NEW.order_id IS DISTINCT FROM OLD.order_id OR NEW.amount_minor IS DISTINCT FROM OLD.amount_minor
     OR NEW.exception_id IS DISTINCT FROM OLD.exception_id OR NEW.request_key IS DISTINCT FROM OLD.request_key
     OR NEW.reserved_by IS DISTINCT FROM OLD.reserved_by OR NEW.reserved_at IS DISTINCT FROM OLD.reserved_at
     OR NEW.expires_at IS DISTINCT FROM OLD.expires_at THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_IDENTITY_IMMUTABLE' USING ERRCODE = '55000';
  END IF;
  IF NOT (OLD.state = 'active' AND NEW.state IN ('converted','released')) THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_TRANSITION_DENIED' USING ERRCODE = '55000';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.guard_credit_exposure_reservation_v1() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER credit_exposure_reservations_guard BEFORE UPDATE OR DELETE ON public.credit_exposure_reservations
  FOR EACH ROW EXECUTE FUNCTION public.guard_credit_exposure_reservation_v1();

-- What an issued invoice still owes in paise, from verified cash (net of reversals and variance already moved to
-- wallet) and applied wallet only. Approved credit is deliberately NOT subtracted: credit is not repayment.
CREATE FUNCTION public.final_invoice_unpaid_receivable_minor_v1(p_final_invoice_id uuid)
RETURNS bigint LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public
AS $$
DECLARE v_fi public.final_invoices%ROWTYPE; v_cash numeric; v_reversed numeric; v_moved numeric; v_wallet numeric;
BEGIN
  SELECT * INTO v_fi FROM public.final_invoices WHERE id = p_final_invoice_id AND status = 'ISSUED';
  IF NOT FOUND THEN RAISE EXCEPTION 'FINAL_INVOICE_NOT_FOUND' USING ERRCODE = 'P0001'; END IF;
  SELECT coalesce(sum(p.verified_amount), 0) INTO v_cash FROM public.order_payments p
   WHERE p.company_id = v_fi.company_id AND p.order_id = v_fi.order_id AND p.proforma_invoice_id = v_fi.proforma_invoice_id
     AND p.commercial_version_id = v_fi.commercial_version_id AND p.currency = v_fi.currency
     AND p.status = 'verified' AND coalesce(p.reversal_status, 'none') = 'none';
  SELECT coalesce(sum(l.amount_minor), 0)::numeric / 100 INTO v_reversed FROM public.finance_receipt_reversal_lines l
   WHERE l.proforma_invoice_id = v_fi.proforma_invoice_id;
  SELECT coalesce(sum(vc.amount_minor), 0)::numeric / 100 INTO v_moved FROM public.final_invoice_variance_credits vc
   WHERE vc.proforma_invoice_id = v_fi.proforma_invoice_id;
  SELECT coalesce(sum(w.amount), 0) INTO v_wallet FROM public.wallet_transactions w
   WHERE w.company_id = v_fi.company_id AND w.order_id = v_fi.order_id AND w.proforma_invoice_id = v_fi.proforma_invoice_id
     AND w.commercial_version_id = v_fi.commercial_version_id AND w.currency = v_fi.currency AND w.direction = 'debit'
     AND NOT EXISTS (SELECT 1 FROM public.wallet_transactions rr WHERE rr.reversal_of_id = w.id);
  RETURN greatest(0, round((v_fi.gross_total - public.invoice_cash_coverage_net_v1(v_cash, v_reversed, v_moved)
    - public.invoice_wallet_coverage_net_v1(v_cash, v_reversed, v_moved, v_wallet)) * 100))::bigint;
END;
$$;
REVOKE ALL ON FUNCTION public.final_invoice_unpaid_receivable_minor_v1(uuid) FROM PUBLIC, anon, authenticated, service_role;

-- An order's receivable counts as utilized exposure once it has physically dispatched (durable dispatch proof, which a
-- later change of clearance cannot undo) or while its latest dispatch clearance is GRANTED (a clearance commitment
-- before release, which returns capacity when revoked unused).
CREATE FUNCTION public.credit_invoice_counts_as_utilized_v1(p_order_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public
AS $$
  SELECT EXISTS (SELECT 1 FROM public.dispatch_proof_packets d WHERE d.order_id = p_order_id)
      OR EXISTS (
        SELECT 1 FROM public.finance_clearance_events e
         WHERE e.order_id = p_order_id AND e.clearance_type = 'DISPATCH' AND e.decision = 'GRANTED'
           AND NOT EXISTS (SELECT 1 FROM public.finance_clearance_events e2
                            WHERE e2.order_id = e.order_id AND e2.clearance_type = 'DISPATCH'
                              AND (e2.created_at, e2.id) > (e.created_at, e.id)));
$$;
REVOKE ALL ON FUNCTION public.credit_invoice_counts_as_utilized_v1(uuid) FROM PUBLIC, anon, authenticated, service_role;

-- Company-level facts. Internal: callers hold the company lock when they act on it.
CREATE FUNCTION public.credit_exposure_company_v1(p_company_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public
AS $$
DECLARE
  v_limit bigint; v_unpaid_dispatched bigint := 0; v_reserved bigint := 0; v_overdue integer := 0; v_unconfirmed integer := 0;
  v_today date := (statement_timestamp() AT TIME ZONE 'Asia/Kolkata')::date; v_due date; v_unpaid bigint; r record;
BEGIN
  SELECT coalesce(round(sum(cr.requested_amount) * 100), 0)::bigint INTO v_limit FROM public.credit_requests cr
   WHERE cr.company_id = p_company_id AND cr.credit_type = 'long_term_limit' AND cr.status = 'approved'
     AND (cr.expires_at IS NULL OR cr.expires_at > statement_timestamp());
  FOR r IN SELECT fi.id, fi.order_id FROM public.final_invoices fi WHERE fi.company_id = p_company_id AND fi.status = 'ISSUED'
  LOOP
    -- Exposure that has left the building or is committed by a live clearance; see credit_invoice_counts_as_utilized_v1.
    CONTINUE WHEN NOT public.credit_invoice_counts_as_utilized_v1(r.order_id);
    v_unpaid := public.final_invoice_unpaid_receivable_minor_v1(r.id);
    CONTINUE WHEN v_unpaid <= 0;
    v_unpaid_dispatched := v_unpaid_dispatched + v_unpaid;
    SELECT d.due_date INTO v_due FROM public.final_invoice_due_dates d WHERE d.final_invoice_id = r.id ORDER BY d.version DESC LIMIT 1;
    IF v_due IS NULL THEN v_unconfirmed := v_unconfirmed + 1; ELSIF v_due < v_today THEN v_overdue := v_overdue + 1; END IF;
  END LOOP;
  FOR r IN SELECT x.final_invoice_id, x.amount_minor FROM public.credit_exposure_reservations x
            WHERE x.company_id = p_company_id AND x.state = 'active'
              AND (x.expires_at IS NULL OR x.expires_at > statement_timestamp())
              AND NOT public.credit_invoice_counts_as_utilized_v1(x.order_id)
  LOOP
    v_reserved := v_reserved + least(r.amount_minor, public.final_invoice_unpaid_receivable_minor_v1(r.final_invoice_id));
  END LOOP;
  RETURN jsonb_build_object('company_id', p_company_id, 'sanctioned_limit_minor', v_limit,
    'unpaid_dispatched_credit_minor', v_unpaid_dispatched, 'active_reserved_minor', v_reserved,
    'headroom_minor', v_limit - v_unpaid_dispatched - v_reserved,
    'company_overdue_count', v_overdue, 'company_unconfirmed_due_dates', v_unconfirmed);
END;
$$;
REVOKE ALL ON FUNCTION public.credit_exposure_company_v1(uuid) FROM PUBLIC, anon, authenticated, service_role;

-- Select the validity of the minimum set of approvals needed to cover the
-- reserved amount, preferring non-expiring then latest-expiring approvals.
-- NULL expiry is indefinite only when indefinite approvals suffice.
CREATE FUNCTION public.credit_coverage_expiry_internal_v1(
 p_required_minor bigint,p_amounts_minor numeric[],p_expiries timestamptz[]
) RETURNS timestamptz LANGUAGE plpgsql IMMUTABLE SET search_path=pg_catalog,public
AS $
DECLARE v_expiry timestamptz;
BEGIN
 IF p_required_minor IS NULL OR p_required_minor<0 THEN
   RAISE EXCEPTION 'CREDIT_COVERAGE_EXPIRY_INPUT_INVALID' USING ERRCODE='22023';
 END IF;
 IF p_required_minor=0 THEN RETURN NULL; END IF;
 IF p_amounts_minor IS NULL OR p_expiries IS NULL OR cardinality(p_amounts_minor)<>cardinality(p_expiries)
    OR EXISTS(SELECT 1 FROM unnest(p_amounts_minor) a(amount) WHERE amount IS NULL OR amount<=0)
    OR coalesce((SELECT round(sum(amount)) FROM unnest(p_amounts_minor) a(amount)),0)<p_required_minor THEN
   RAISE EXCEPTION 'CREDIT_COVERAGE_EXPIRY_INPUT_INVALID' USING ERRCODE='22023';
 END IF;
 SELECT q.expiry INTO v_expiry FROM (
   SELECT x.expiry, sum(x.amount) OVER(ORDER BY x.expiry DESC NULLS FIRST, x.ordinality ROWS UNBOUNDED PRECEDING) AS covered
    FROM unnest(p_amounts_minor,p_expiries) WITH ORDINALITY AS x(amount,expiry,ordinality)
 ) q WHERE round(q.covered)>=p_required_minor ORDER BY q.expiry DESC NULLS FIRST LIMIT 1;
 RETURN v_expiry;
END;
$;
REVOKE ALL ON FUNCTION public.credit_coverage_expiry_internal_v1(bigint,numeric[],timestamptz[]) FROM PUBLIC,anon,authenticated,service_role;

-- Invoice-level facts for settlement. Cheap while the rollout is disabled: company aggregates are added only when on.
CREATE FUNCTION public.credit_exposure_for_invoice_v1(p_final_invoice_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public
AS $$
DECLARE
  v_fi public.final_invoices%ROWTYPE; v_enabled boolean; v_unpaid bigint; v_credit bigint; v_due date; v_res public.credit_exposure_reservations%ROWTYPE;
  v_credit_expires timestamptz;
BEGIN
  SELECT * INTO v_fi FROM public.final_invoices WHERE id = p_final_invoice_id AND status = 'ISSUED';
  IF NOT FOUND THEN RAISE EXCEPTION 'FINAL_INVOICE_NOT_FOUND' USING ERRCODE = 'P0001'; END IF;
  v_enabled := coalesce((SELECT enabled FROM public.finance_credit_exposure_rollout WHERE singleton), false);
  v_unpaid := public.final_invoice_unpaid_receivable_minor_v1(p_final_invoice_id);
  SELECT CASE WHEN v_fi.currency = 'INR' THEN coalesce(round(sum(cr.requested_amount) * 100), 0)::bigint ELSE 0 END INTO v_credit
    FROM public.credit_requests cr
   WHERE cr.company_id = v_fi.company_id AND cr.order_id = v_fi.order_id AND cr.proforma_invoice_id = v_fi.proforma_invoice_id
     AND cr.commercial_version_id = v_fi.commercial_version_id AND cr.status = 'approved'
     AND (cr.expires_at IS NULL OR cr.expires_at > statement_timestamp());
  -- A non-expiring approval protects only the amount it actually covers.
  -- Mixed approvals expire when the remaining valid amount can no longer
  -- support the reserved credit coverage.
  SELECT public.credit_coverage_expiry_internal_v1(least(v_unpaid,v_credit),
    array_agg(cr.requested_amount*100 ORDER BY cr.id),array_agg(cr.expires_at ORDER BY cr.id)) INTO v_credit_expires
    FROM public.credit_requests cr
   WHERE cr.company_id = v_fi.company_id AND cr.order_id = v_fi.order_id AND cr.proforma_invoice_id = v_fi.proforma_invoice_id
     AND cr.commercial_version_id = v_fi.commercial_version_id AND cr.status = 'approved'
     AND (cr.expires_at IS NULL OR cr.expires_at > statement_timestamp());
  SELECT d.due_date INTO v_due FROM public.final_invoice_due_dates d WHERE d.final_invoice_id = p_final_invoice_id ORDER BY d.version DESC LIMIT 1;
  SELECT * INTO v_res FROM public.credit_exposure_reservations WHERE final_invoice_id = p_final_invoice_id AND state = 'active'
     AND (expires_at IS NULL OR expires_at > statement_timestamp());
  RETURN jsonb_build_object('credit_gate_enabled', v_enabled, 'credit_is_repayment', false,
    'unpaid_receivable_minor', v_unpaid, 'approved_credit_minor', v_credit, 'credit_covered_minor', least(v_unpaid, v_credit),
    'credit_expires_at', v_credit_expires, 'invoice_counts_as_utilized', public.credit_invoice_counts_as_utilized_v1(v_fi.order_id),
    'due_date', v_due, 'due_date_confirmed', v_due IS NOT NULL,
    'active_reservation_minor', coalesce(v_res.amount_minor, 0), 'active_reservation_exception', v_res.exception_id IS NOT NULL)
    || CASE WHEN v_enabled THEN public.credit_exposure_company_v1(v_fi.company_id) ELSE '{}'::jsonb END;
END;
$$;
REVOKE ALL ON FUNCTION public.credit_exposure_for_invoice_v1(uuid) FROM PUBLIC, anon, authenticated, service_role;

-- Finance sets the authoritative due date: invoice_date plus sanctioned credit days, or an explicit commercial date.
CREATE FUNCTION public.set_final_invoice_due_date_v1(
  p_final_invoice_id uuid, p_due_date date, p_basis text, p_credit_days integer,
  p_reason text, p_evidence_reference text, p_idempotency_key text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_actor uuid := auth.uid(); v_role text; v_fi public.final_invoices%ROWTYPE; v_prior public.final_invoice_due_dates%ROWTYPE; v_version integer;
  v_latest public.final_invoice_due_dates%ROWTYPE;
  v_sanction public.final_invoice_credit_term_proposals%ROWTYPE;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'FINAL_INVOICE_DUE_DATE_APPROVER_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_final_invoice_id IS NULL OR p_due_date IS NULL OR p_basis IS NULL OR p_basis NOT IN ('credit_days','commercial_version')
     OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 512
     OR p_evidence_reference IS NULL OR length(btrim(p_evidence_reference)) NOT BETWEEN 1 AND 256
     OR p_idempotency_key IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9._-]{16,128}$'
     OR (p_basis = 'credit_days' AND (p_credit_days IS NULL OR p_credit_days NOT BETWEEN 0 AND 365))
     OR (p_basis = 'commercial_version' AND p_credit_days IS NOT NULL) THEN
    RAISE EXCEPTION 'FINAL_INVOICE_DUE_DATE_EVIDENCE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_fi FROM public.final_invoices WHERE id = p_final_invoice_id AND status = 'ISSUED';
  IF NOT FOUND THEN RAISE EXCEPTION 'FINAL_INVOICE_NOT_FOUND' USING ERRCODE = 'P0001'; END IF;
  IF (p_basis = 'credit_days' AND p_due_date <> v_fi.invoice_date + p_credit_days)
     OR (p_basis = 'commercial_version' AND (p_due_date < v_fi.invoice_date OR p_due_date > v_fi.invoice_date + 365)) THEN
    RAISE EXCEPTION 'FINAL_INVOICE_DUE_DATE_INVALID' USING ERRCODE = '22023';
  END IF;
  PERFORM public.lock_finance_dispatch_eligibility_company_v1(v_fi.company_id);
  SELECT * INTO v_prior FROM public.final_invoice_due_dates WHERE company_id = v_fi.company_id AND request_key = p_idempotency_key;
  IF FOUND THEN
    IF v_prior.final_invoice_id IS DISTINCT FROM p_final_invoice_id OR v_prior.due_date IS DISTINCT FROM p_due_date
       OR v_prior.basis IS DISTINCT FROM p_basis OR v_prior.credit_days IS DISTINCT FROM p_credit_days OR v_prior.set_by IS DISTINCT FROM v_actor
       OR v_prior.reason IS DISTINCT FROM btrim(p_reason) OR v_prior.evidence_reference IS DISTINCT FROM btrim(p_evidence_reference) THEN
      RAISE EXCEPTION 'FINAL_INVOICE_DUE_DATE_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN jsonb_build_object('final_invoice_id', p_final_invoice_id, 'version', v_prior.version, 'due_date', v_prior.due_date, 'already_applied', true);
  END IF;
  -- Every due date, including the first, must match a separately sanctioned
  -- term for this exact invoice/company/commercial version. No inference from
  -- credit expiry or free-text evidence, and no unsanctioned extension.
  SELECT p.* INTO v_sanction FROM public.final_invoice_credit_term_proposals p
    JOIN public.final_invoice_credit_term_approvals a ON a.proposal_id=p.id
   WHERE p.final_invoice_id=v_fi.id AND p.company_id=v_fi.company_id
     AND p.commercial_version_id=v_fi.commercial_version_id AND a.approved_by<>p.proposed_by
   ORDER BY p.version DESC LIMIT 1;
  IF NOT FOUND OR p_due_date IS DISTINCT FROM v_fi.invoice_date+v_sanction.credit_days
     OR (p_basis='credit_days' AND p_credit_days IS DISTINCT FROM v_sanction.credit_days) THEN
    RAISE EXCEPTION 'FINAL_INVOICE_DUE_DATE_SANCTION_REQUIRED' USING ERRCODE='55000';
  END IF;
  -- A later due date additionally needs an independent setter.
  SELECT * INTO v_latest FROM public.final_invoice_due_dates WHERE final_invoice_id = p_final_invoice_id ORDER BY version DESC LIMIT 1;
  IF FOUND AND p_due_date > v_latest.due_date AND v_latest.set_by = v_actor THEN
    RAISE EXCEPTION 'FINAL_INVOICE_DUE_DATE_EXTENSION_INDEPENDENT_APPROVER_REQUIRED' USING ERRCODE = '42501';
  END IF;
  SELECT coalesce(max(version), 0) + 1 INTO v_version FROM public.final_invoice_due_dates WHERE final_invoice_id = p_final_invoice_id;
  INSERT INTO public.final_invoice_due_dates(final_invoice_id, version, company_id, due_date, basis, credit_days, sanction_id, reason, evidence_reference, set_by, request_key)
  VALUES (p_final_invoice_id, v_version, v_fi.company_id, p_due_date, p_basis, p_credit_days, v_sanction.id, btrim(p_reason), btrim(p_evidence_reference), v_actor, p_idempotency_key);
  RETURN jsonb_build_object('final_invoice_id', p_final_invoice_id, 'version', v_version, 'due_date', p_due_date, 'already_applied', false);
END;
$$;
REVOKE ALL ON FUNCTION public.set_final_invoice_due_date_v1(uuid,date,text,integer,text,text,text) FROM PUBLIC, anon, authenticated, service_role;

-- Atomic reservation of revolving credit exposure for the part of an invoice that approved credit carries to dispatch.
-- Takes the same company lock as dispatch clearance, so two reservations or a reservation and a clearance serialise.
-- The limit is never bypassable; overdue or unconfirmed-due-date receivables block unless a governed exception is given.
CREATE FUNCTION public.reserve_credit_exposure_v1(
  p_final_invoice_id uuid, p_evidence_reference text, p_idempotency_key text, p_overdue_exception_reason text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_actor uuid := auth.uid(); v_role text; v_fi public.final_invoices%ROWTYPE; v_prior public.credit_exposure_reservations%ROWTYPE;
  v_exposure jsonb; v_covered bigint; v_blocking integer; v_exception uuid; v_id uuid; v_reason text := nullif(btrim(p_overdue_exception_reason), '');
  v_expires timestamptz;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_APPROVER_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_final_invoice_id IS NULL OR p_evidence_reference IS NULL OR length(btrim(p_evidence_reference)) NOT BETWEEN 1 AND 256
     OR p_idempotency_key IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9._-]{16,128}$'
     OR (v_reason IS NOT NULL AND length(v_reason) NOT BETWEEN 10 AND 512) THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_EVIDENCE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_fi FROM public.final_invoices WHERE id = p_final_invoice_id AND status = 'ISSUED';
  IF NOT FOUND THEN RAISE EXCEPTION 'FINAL_INVOICE_NOT_FOUND' USING ERRCODE = 'P0001'; END IF;
  PERFORM public.lock_finance_dispatch_eligibility_v1(v_fi.order_id);
  PERFORM public.lock_finance_dispatch_eligibility_company_v1(v_fi.company_id);
  SELECT * INTO v_prior FROM public.credit_exposure_reservations WHERE company_id = v_fi.company_id AND request_key = p_idempotency_key;
  IF FOUND THEN
    IF v_prior.final_invoice_id IS DISTINCT FROM p_final_invoice_id OR v_prior.reserved_by IS DISTINCT FROM v_actor THEN
      RAISE EXCEPTION 'CREDIT_RESERVATION_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN jsonb_build_object('reservation_id', v_prior.id, 'amount_minor', v_prior.amount_minor, 'state', v_prior.state, 'already_applied', true);
  END IF;
  -- A reservation whose approval has lapsed cannot fund clearance, so it is closed (audit row kept) before it can block
  -- this or any other reservation for the company.
  UPDATE public.credit_exposure_reservations
     SET state = 'released', closed_by = v_actor, closed_at = statement_timestamp(),
         close_reason = 'Expired with the credit approval it was reserved against'
   WHERE company_id = v_fi.company_id AND state = 'active' AND expires_at IS NOT NULL AND expires_at <= statement_timestamp();
  IF EXISTS (SELECT 1 FROM public.credit_exposure_reservations WHERE final_invoice_id = p_final_invoice_id AND state = 'active') THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_ALREADY_ACTIVE' USING ERRCODE = '55000';
  END IF;
  v_exposure := public.credit_exposure_company_v1(v_fi.company_id) || public.credit_exposure_for_invoice_v1(p_final_invoice_id);
  v_expires := nullif(v_exposure ->> 'credit_expires_at', '')::timestamptz;
  v_covered := (v_exposure ->> 'credit_covered_minor')::bigint;
  IF v_covered <= 0 THEN RAISE EXCEPTION 'CREDIT_RESERVATION_NOT_REQUIRED' USING ERRCODE = '55000'; END IF;
  -- An invoice already counted as utilized (dispatched, or under a live clearance) is charged through its receivable;
  -- reserving it as well would charge the same credit twice.
  IF public.credit_invoice_counts_as_utilized_v1(v_fi.order_id) THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_INVOICE_ALREADY_UTILIZED' USING ERRCODE = '55000';
  END IF;
  IF (v_exposure ->> 'sanctioned_limit_minor')::bigint <= 0 THEN RAISE EXCEPTION 'CREDIT_NOT_SANCTIONED' USING ERRCODE = '55000'; END IF;
  IF (v_exposure ->> 'headroom_minor')::bigint < v_covered THEN RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED' USING ERRCODE = '55000'; END IF;
  v_blocking := (v_exposure ->> 'company_overdue_count')::integer + (v_exposure ->> 'company_unconfirmed_due_dates')::integer;
  IF v_blocking > 0 THEN
    IF v_reason IS NULL THEN RAISE EXCEPTION 'CREDIT_OVERDUE_BLOCK' USING ERRCODE = '55000'; END IF;
    INSERT INTO public.credit_policy_exceptions(company_id, final_invoice_id, kind, reason, evidence_reference, granted_by, granted_role, facts_snapshot)
    VALUES (v_fi.company_id, p_final_invoice_id, 'overdue_override', v_reason, btrim(p_evidence_reference), v_actor, v_role, v_exposure)
    RETURNING id INTO v_exception;
  END IF;
  INSERT INTO public.credit_exposure_reservations(company_id, final_invoice_id, order_id, amount_minor, exception_id, evidence_reference, request_key, reserved_by, expires_at)
  VALUES (v_fi.company_id, p_final_invoice_id, v_fi.order_id, v_covered, v_exception, btrim(p_evidence_reference), p_idempotency_key, v_actor, v_expires)
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('reservation_id', v_id, 'amount_minor', v_covered, 'state', 'active', 'exception_id', v_exception,
    'expires_at', v_expires, 'already_applied', false);
END;
$$;
REVOKE ALL ON FUNCTION public.reserve_credit_exposure_v1(uuid,text,text,text) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.release_credit_exposure_v1(p_reservation_id uuid, p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_actor uuid := auth.uid(); v_role text; v_res public.credit_exposure_reservations%ROWTYPE;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_APPROVER_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_reservation_id IS NULL OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 512 THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_EVIDENCE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_res FROM public.credit_exposure_reservations WHERE id = p_reservation_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'CREDIT_RESERVATION_NOT_FOUND' USING ERRCODE = 'P0002'; END IF;
  PERFORM public.lock_finance_dispatch_eligibility_company_v1(v_res.company_id);
  SELECT * INTO v_res FROM public.credit_exposure_reservations WHERE id = p_reservation_id FOR UPDATE;
  IF v_res.state = 'released' AND v_res.closed_by = v_actor AND v_res.close_reason = btrim(p_reason) THEN
    RETURN jsonb_build_object('reservation_id', p_reservation_id, 'state', 'released', 'already_applied', true);
  END IF;
  IF v_res.state <> 'active' THEN RAISE EXCEPTION 'CREDIT_RESERVATION_TRANSITION_DENIED' USING ERRCODE = '55000'; END IF;
  UPDATE public.credit_exposure_reservations SET state = 'released', closed_by = v_actor, closed_at = statement_timestamp(), close_reason = btrim(p_reason)
   WHERE id = p_reservation_id;
  RETURN jsonb_build_object('reservation_id', p_reservation_id, 'state', 'released', 'already_applied', false);
END;
$$;
REVOKE ALL ON FUNCTION public.release_credit_exposure_v1(uuid,text) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.list_credit_exposure_v1(p_company_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_actor uuid := auth.uid(); v_role text;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','FINANCE_EXEC','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'CREDIT_EXPOSURE_FINANCE_REQUIRED' USING ERRCODE = '42501';
  END IF;
  RETURN jsonb_build_object('gate_enabled', coalesce((SELECT enabled FROM public.finance_credit_exposure_rollout WHERE singleton), false),
    'credit_is_repayment', false, 'exposure', public.credit_exposure_company_v1(p_company_id),
    'reservations', coalesce((SELECT jsonb_agg(jsonb_build_object('reservation_id', x.id, 'final_invoice_id', x.final_invoice_id,
        'amount_minor', x.amount_minor, 'state', x.state, 'has_exception', x.exception_id IS NOT NULL, 'reserved_at', x.reserved_at,
        'expires_at', x.expires_at)
        ORDER BY x.reserved_at DESC, x.id) FROM (SELECT * FROM public.credit_exposure_reservations WHERE company_id = p_company_id
        ORDER BY reserved_at DESC, id LIMIT 50) x), '[]'::jsonb));
END;
$$;
REVOKE ALL ON FUNCTION public.list_credit_exposure_v1(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.list_credit_exposure_v1(uuid) TO authenticated;

-- Settlement facts now carry the credit exposure facts. All previous keys are unchanged.
CREATE OR REPLACE FUNCTION public.get_final_settlement_facts_v1(p_final_invoice_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path=pg_catalog,public,auth
AS $$
DECLARE v_invoice public.final_invoices%rowtype; v_payment jsonb; v_verified numeric; v_wallet numeric; v_credit numeric; v_net numeric; v_excess numeric; v_exposure jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_internal_staff(auth.uid()) THEN RAISE EXCEPTION 'FINAL_SETTLEMENT_INTERNAL_ONLY' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_invoice FROM public.final_invoices WHERE id=p_final_invoice_id AND status='ISSUED';
  IF NOT FOUND THEN RAISE EXCEPTION 'FINAL_INVOICE_NOT_FOUND' USING ERRCODE='P0001'; END IF;
  v_payment:=public.get_order_payment_facts_v1(v_invoice.proforma_invoice_id);
  v_verified:=coalesce((v_payment->>'verified_total')::numeric,0);
  SELECT coalesce(sum(amount),0) INTO v_wallet FROM public.wallet_transactions
   WHERE order_id=v_invoice.order_id AND proforma_invoice_id=v_invoice.proforma_invoice_id
     AND commercial_version_id=v_invoice.commercial_version_id AND direction='debit';
  -- Variance already credited back to wallet that verified cash could not carry came out of applied wallet.
  v_wallet:=greatest(0,v_wallet-coalesce((v_payment->>'variance_moved_from_wallet')::numeric,0));
  SELECT coalesce(sum(requested_amount),0) INTO v_credit FROM public.credit_requests
   WHERE order_id=v_invoice.order_id AND proforma_invoice_id=v_invoice.proforma_invoice_id
     AND commercial_version_id=v_invoice.commercial_version_id AND status='approved'
     AND (expires_at IS NULL OR expires_at>statement_timestamp());
  v_net:=greatest(0,round(v_invoice.gross_total-v_verified-v_wallet-v_credit,2));
  v_excess:=greatest(0,round(v_verified+v_wallet+v_credit-v_invoice.gross_total,2));
  v_exposure:=public.credit_exposure_for_invoice_v1(v_invoice.id);
  RETURN jsonb_build_object('final_invoice_id',v_invoice.id,'order_id',v_invoice.order_id,'pi_id',v_invoice.proforma_invoice_id,
    'commercial_version_id',v_invoice.commercial_version_id,'invoice_gross_total',v_invoice.gross_total,
    'verified_payment_total',v_verified,'wallet_applied_total',v_wallet,'approved_credit_total',v_credit,
    'net_due',v_net,'excess_coverage',v_excess,'settled_for_dispatch',(v_net<=0.01),'payment_facts',v_payment,
    'credit_exposure',v_exposure,'facts_as_of',statement_timestamp(),'settlement_facts_only',true);
END;
$$;


-- Dispatch clearance: when the rollout is enabled and approved credit carries part of the balance, GRANTED needs an
-- active reservation covering it, no unexcepted overdue receivable and headroom; the reservation is then converted.
CREATE OR REPLACE FUNCTION public.decide_finance_dispatch_clearance_v1(
  p_final_invoice_id uuid,
  p_decision text,
  p_reason text,
  p_evidence_reference text,
  p_correlation_id text,
  p_idempotency_key text,
  p_actor_id uuid DEFAULT auth.uid()
) RETURNS TABLE(clearance_event_id uuid,decision text,already_decided boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public,auth,extensions
AS $$
DECLARE v_actor uuid:=coalesce(p_actor_id,auth.uid()); v_role text; v_decision text:=upper(btrim(coalesce(p_decision,'')));
  v_invoice public.final_invoices%rowtype; v_settlement jsonb; v_eway public.eway_bill_evidence%rowtype;
  v_latest public.finance_clearance_events%rowtype; v_existing public.finance_clearance_idempotency%rowtype;
  v_event public.finance_clearance_events%rowtype; v_operation text; v_fingerprint text; v_response jsonb;
  v_res public.credit_exposure_reservations%rowtype; v_exposure jsonb; v_credit_minor bigint;
BEGIN
  v_role:=public.assert_finance_clearance_actor_v1(v_actor);
  IF v_decision NOT IN('GRANTED','DENIED','REVOKED') OR length(btrim(coalesce(p_reason,'')))<5
     OR nullif(btrim(p_evidence_reference),'') IS NULL OR nullif(btrim(p_correlation_id),'') IS NULL OR nullif(btrim(p_idempotency_key),'') IS NULL THEN
    RAISE EXCEPTION 'FINANCE_DISPATCH_CLEARANCE_EVIDENCE_REQUIRED' USING ERRCODE='P0001';
  END IF;
  SELECT * INTO v_invoice FROM public.final_invoices WHERE id=p_final_invoice_id AND status='ISSUED';
  IF NOT FOUND THEN RAISE EXCEPTION 'FINAL_INVOICE_NOT_FOUND' USING ERRCODE='P0001'; END IF;
  PERFORM public.lock_finance_dispatch_eligibility_v1(v_invoice.order_id);
  PERFORM public.lock_finance_dispatch_eligibility_company_v1(v_invoice.company_id);
  PERFORM public.assert_active_operations_clearance_v1(v_invoice.order_id);
  v_settlement:=public.get_final_settlement_facts_v1(p_final_invoice_id);
  SELECT * INTO v_eway FROM public.eway_bill_evidence WHERE final_invoice_id=p_final_invoice_id ORDER BY created_at DESC LIMIT 1;

  SELECT * INTO v_latest FROM public.finance_clearance_events e
   WHERE e.order_id=v_invoice.order_id AND e.clearance_type='DISPATCH' ORDER BY e.created_at DESC,e.id DESC LIMIT 1;
  IF v_decision='GRANTED' THEN
    IF coalesce((v_settlement->>'settled_for_dispatch')::boolean,false) IS NOT TRUE THEN
      RAISE EXCEPTION 'FINANCE_DISPATCH_CLEARANCE_BALANCE_OUTSTANDING' USING ERRCODE='55000';
    END IF;
    IF v_eway.id IS NULL OR v_eway.status NOT IN('VALIDATED','NOT_REQUIRED')
       OR (v_eway.status='VALIDATED' AND v_eway.valid_until IS NOT NULL AND v_eway.valid_until<=statement_timestamp()) THEN
      RAISE EXCEPTION 'FINANCE_DISPATCH_CLEARANCE_EWAY_REQUIRED' USING ERRCODE='55000';
    END IF;
  END IF;
  IF v_decision='REVOKED' AND (v_latest.id IS NULL OR v_latest.decision<>'GRANTED') THEN
    RAISE EXCEPTION 'FINANCE_DISPATCH_CLEARANCE_NOT_ACTIVE' USING ERRCODE='55000';
  END IF;

  v_operation:=CASE v_decision WHEN 'GRANTED' THEN 'GRANT_DISPATCH' WHEN 'DENIED' THEN 'DENY_DISPATCH' ELSE 'REVOKE_DISPATCH' END;
  v_fingerprint:=encode(extensions.digest(jsonb_build_object('operation',v_operation,'final_invoice_id',p_final_invoice_id,
    'reason',btrim(p_reason),'evidence_reference',btrim(p_evidence_reference),'correlation_id',btrim(p_correlation_id),
    -- Canonical settlement for the fingerprint: the keys this change family added (credit exposure, variance and reversal
    -- netting inside payment facts) are excluded, so a retry of a decision stored before the upgrade still replays
    -- while a changed evidence, amount or payment still conflicts.
    'settlement',jsonb_set(v_settlement-'facts_as_of'-'credit_exposure','{payment_facts}',
      (v_settlement->'payment_facts')-'variance_moved_to_wallet'-'variance_moved_from_wallet'-'reversed_receipts'),
    'eway_evidence_id',v_eway.id)::text,'sha256'),'hex');
  SELECT * INTO v_existing FROM public.finance_clearance_idempotency WHERE idempotency_key=btrim(p_idempotency_key) FOR UPDATE;
  IF FOUND THEN
    IF v_existing.actor_id IS DISTINCT FROM v_actor OR v_existing.request_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION 'FINANCE_CLEARANCE_IDEMPOTENCY_CONFLICT' USING ERRCODE='23505';
    END IF;
    RETURN QUERY SELECT v_existing.clearance_event_id,(v_existing.response->>'decision')::text,true; RETURN;
  END IF;

  -- Any active reservation for this invoice is settled by a grant: converted when the grant uses credit, released when
  -- verified funds already cover dispatch (or the approval lapsed), so it cannot be counted again next to the receivable.
  IF v_decision='GRANTED' THEN
    v_exposure:=v_settlement->'credit_exposure';
    v_credit_minor:=coalesce((v_exposure->>'credit_covered_minor')::bigint,0);
    SELECT * INTO v_res FROM public.credit_exposure_reservations WHERE final_invoice_id=p_final_invoice_id AND state='active' FOR UPDATE;
  END IF;
  -- Revolving credit gate (rollout-controlled). Runs after the idempotent replay, so replays stay stable.
  IF v_decision='GRANTED' AND coalesce((SELECT r.enabled FROM public.finance_credit_exposure_rollout r WHERE r.singleton),false) THEN
    IF v_credit_minor>0 THEN
      IF v_res.id IS NULL OR v_res.amount_minor<v_credit_minor
         OR (v_res.expires_at IS NOT NULL AND v_res.expires_at<=statement_timestamp()) THEN
        RAISE EXCEPTION 'FINANCE_DISPATCH_CLEARANCE_CREDIT_RESERVATION_REQUIRED' USING ERRCODE='55000';
      END IF;
      IF coalesce((v_exposure->>'company_overdue_count')::integer,0)+coalesce((v_exposure->>'company_unconfirmed_due_dates')::integer,0)>0
         AND v_res.exception_id IS NULL THEN
        RAISE EXCEPTION 'FINANCE_DISPATCH_CLEARANCE_OVERDUE_BLOCK' USING ERRCODE='55000';
      END IF;
      IF coalesce((v_exposure->>'headroom_minor')::bigint,-1)<0 THEN
        RAISE EXCEPTION 'FINANCE_DISPATCH_CLEARANCE_CREDIT_LIMIT_EXCEEDED' USING ERRCODE='55000';
      END IF;
    END IF;
  END IF;

  INSERT INTO public.finance_clearance_events(order_id,company_id,proforma_invoice_id,commercial_version_id,clearance_type,decision,
    commercial_value,required_advance,verified_payment_amount,wallet_applied_amount,approved_credit_amount,covered_amount,
    reason,evidence_reference,actor_id,actor_role,source_channel,source_reference,correlation_id,idempotency_key,facts_snapshot)
  VALUES(v_invoice.order_id,v_invoice.company_id,v_invoice.proforma_invoice_id,v_invoice.commercial_version_id,'DISPATCH',v_decision,
    v_invoice.gross_total,0,(v_settlement->>'verified_payment_total')::numeric,(v_settlement->>'wallet_applied_total')::numeric,
    (v_settlement->>'approved_credit_total')::numeric,
    (v_settlement->>'verified_payment_total')::numeric+(v_settlement->>'wallet_applied_total')::numeric+(v_settlement->>'approved_credit_total')::numeric,
    btrim(p_reason),btrim(p_evidence_reference),v_actor,v_role,'FINANCE',p_final_invoice_id::text,btrim(p_correlation_id),btrim(p_idempotency_key),
    jsonb_build_object('final_invoice_id',p_final_invoice_id,'settlement',v_settlement,'eway_evidence_id',v_eway.id,'dispatch_release_mutated',false))
  RETURNING * INTO v_event;
  IF v_res.id IS NOT NULL THEN
    IF v_credit_minor>0 AND (v_res.expires_at IS NULL OR v_res.expires_at>statement_timestamp()) THEN
      UPDATE public.credit_exposure_reservations SET state='converted',closed_by=v_actor,closed_at=statement_timestamp(),close_reason='Converted by dispatch clearance' WHERE id=v_res.id;
    ELSE
      UPDATE public.credit_exposure_reservations SET state='released',closed_by=v_actor,closed_at=statement_timestamp(),
        close_reason='Released by dispatch clearance: verified funds cover dispatch or the credit approval lapsed' WHERE id=v_res.id;
    END IF;
  END IF;
  v_response:=jsonb_build_object('clearance_event_id',v_event.id,'decision',v_event.decision,'clearance_type','DISPATCH','order_id',v_invoice.order_id);
  INSERT INTO public.finance_clearance_idempotency(idempotency_key,operation,request_fingerprint,clearance_event_id,actor_id,response)
  VALUES(btrim(p_idempotency_key),v_operation,v_fingerprint,v_event.id,v_actor,v_response);
  RETURN QUERY SELECT v_event.id,v_event.decision,false;
END;
$$;


-- Repayment review keeps credit separate from cash and wallet. It now nets receipt reversals and variance already
-- moved to wallet, and reports the authoritative due date instead of an always-false confirmation flag.
CREATE OR REPLACE FUNCTION public.get_company_repayment_review_v1(p_company_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,public,auth
AS $$
DECLARE v_role text; v_rows jsonb; v_company public.companies%ROWTYPE;
BEGIN
 v_role:=public.assert_credit_actor_v1(auth.uid(),'SHORT_TERM');
 IF v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','FINANCE_EXEC','ADMIN','SUPER_ADMIN','OWNER') THEN
   RAISE EXCEPTION 'REPAYMENT_REVIEW_FINANCE_REQUIRED' USING ERRCODE='42501';
 END IF;
 SELECT * INTO v_company FROM public.companies WHERE id=p_company_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'REPAYMENT_REVIEW_COMPANY_NOT_FOUND' USING ERRCODE='P0002'; END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object(
   'invoice_id',q.id,'order_id',q.order_id,'invoice_number',q.invoice_number,'invoice_date',q.invoice_date,'currency',q.currency,
   'gross_minor',round(q.gross_total*100)::bigint,'cash_verified_minor',round(q.cash_verified*100)::bigint,
   'wallet_applied_minor',round(q.wallet_applied*100)::bigint,'approved_credit_minor',round(q.approved_credit*100)::bigint,
   'unpaid_before_adjustments_minor',round(greatest(0,q.gross_total-q.cash_verified-q.wallet_applied)*100)::bigint,
   'adjustment_count',q.adjustment_count,'ambiguous_invoice_binding',q.ambiguous_invoice_binding,
   'due_date_confirmed',EXISTS(SELECT 1 FROM public.final_invoice_due_dates d WHERE d.final_invoice_id=q.id),
   'due_date',(SELECT d.due_date FROM public.final_invoice_due_dates d WHERE d.final_invoice_id=q.id ORDER BY d.version DESC LIMIT 1)
 ) ORDER BY q.invoice_date,q.id),'[]'::jsonb) INTO v_rows
 FROM (
   SELECT x.*,
    public.invoice_cash_coverage_net_v1(x.cash_raw, x.reversed_amt, x.moved_amt) AS cash_verified,
    public.invoice_wallet_coverage_net_v1(x.cash_raw, x.reversed_amt, x.moved_amt, x.wallet_raw) AS wallet_applied
   FROM (
   SELECT fi.*,
    coalesce((SELECT sum(p.verified_amount) FROM public.order_payments p
      WHERE p.company_id=fi.company_id AND p.order_id=fi.order_id AND p.proforma_invoice_id=fi.proforma_invoice_id
        AND p.commercial_version_id=fi.commercial_version_id AND p.currency=fi.currency
        AND p.status='verified' AND coalesce(p.reversal_status,'none')='none'),0) AS cash_raw,
    coalesce((SELECT sum(l.amount_minor) FROM public.finance_receipt_reversal_lines l WHERE l.proforma_invoice_id=fi.proforma_invoice_id),0)::numeric/100 AS reversed_amt,
    coalesce((SELECT sum(vc.amount_minor) FROM public.final_invoice_variance_credits vc WHERE vc.proforma_invoice_id=fi.proforma_invoice_id),0)::numeric/100 AS moved_amt,
    coalesce((SELECT sum(w.amount) FROM public.wallet_transactions w
      WHERE w.company_id=fi.company_id AND w.order_id=fi.order_id AND w.proforma_invoice_id=fi.proforma_invoice_id
        AND w.commercial_version_id=fi.commercial_version_id AND w.currency=fi.currency AND w.direction='debit'
        AND NOT EXISTS(SELECT 1 FROM public.wallet_transactions rr WHERE rr.reversal_of_id=w.id)),0) AS wallet_raw,
    CASE WHEN fi.currency='INR' THEN coalesce((SELECT sum(cr.requested_amount) FROM public.credit_requests cr
      WHERE cr.company_id=fi.company_id AND cr.order_id=fi.order_id AND cr.proforma_invoice_id=fi.proforma_invoice_id
        AND cr.commercial_version_id=fi.commercial_version_id AND cr.status='approved'
        AND (cr.expires_at IS NULL OR cr.expires_at>statement_timestamp())),0) ELSE 0 END AS approved_credit,
    (SELECT count(*) FROM public.commercial_adjustments a WHERE a.final_invoice_id=fi.id) AS adjustment_count,
    EXISTS(SELECT 1 FROM public.final_invoices f2 WHERE f2.id<>fi.id AND f2.proforma_invoice_id=fi.proforma_invoice_id
      AND f2.status='ISSUED') AS ambiguous_invoice_binding
   FROM public.final_invoices fi WHERE fi.company_id=p_company_id AND fi.status='ISSUED'
   ORDER BY fi.invoice_date DESC,fi.id LIMIT 100
   ) x
 ) q;
 RETURN jsonb_build_object('contract','OA-FIN-PAY-002','company_id',p_company_id,
   'credit_is_repayment',false,'auto_credit_authorization_ready',false,'review_only',true,
   'credit_exposure_gate_enabled',coalesce((SELECT r.enabled FROM public.finance_credit_exposure_rollout r WHERE r.singleton),false),
   'truncated', (SELECT count(*)>100 FROM public.final_invoices fi WHERE fi.company_id=p_company_id AND fi.status='ISSUED'),
   'rows',v_rows,'facts_as_of',statement_timestamp());
END;
$$;

),
 UNIQUE(final_invoice_id,version),
 UNIQUE(company_id,request_key)
);
ALTER TABLE public.final_invoice_credit_term_proposals ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.final_invoice_credit_term_proposals FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER final_invoice_credit_term_proposals_immutable BEFORE UPDATE OR DELETE ON public.final_invoice_credit_term_proposals
 FOR EACH ROW EXECUTE FUNCTION public.prevent_finance_receipt_rewrite_v1();

CREATE TABLE public.final_invoice_credit_term_approvals (
 proposal_id uuid PRIMARY KEY REFERENCES public.final_invoice_credit_term_proposals(id),
 approved_by uuid NOT NULL REFERENCES auth.users(id),
 reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 512),
 evidence_reference text NOT NULL CHECK(length(btrim(evidence_reference)) BETWEEN 1 AND 256),
 approved_at timestamptz NOT NULL DEFAULT statement_timestamp()
);
ALTER TABLE public.final_invoice_credit_term_approvals ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.final_invoice_credit_term_approvals FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER final_invoice_credit_term_approvals_immutable BEFORE UPDATE OR DELETE ON public.final_invoice_credit_term_approvals
 FOR EACH ROW EXECUTE FUNCTION public.prevent_finance_receipt_rewrite_v1();

CREATE FUNCTION public.propose_final_invoice_credit_term_v1(
 p_final_invoice_id uuid,p_credit_days integer,p_reason text,p_evidence_reference text,p_request_key text
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public,auth
AS $
DECLARE v_actor uuid:=auth.uid(); v_role text; v_fi public.final_invoices%ROWTYPE;
 v_prior public.final_invoice_credit_term_proposals%ROWTYPE; v_id uuid; v_version integer;
BEGIN
 v_role:=public.assert_credit_actor_v1(v_actor,'SHORT_TERM');
 IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','ADMIN','SUPER_ADMIN','OWNER') THEN
   RAISE EXCEPTION 'CREDIT_TERM_PROPOSER_REQUIRED' USING ERRCODE='42501';
 END IF;
 IF p_credit_days IS NULL OR p_credit_days NOT BETWEEN 0 AND 365
   OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 512
   OR p_evidence_reference IS NULL OR length(btrim(p_evidence_reference)) NOT BETWEEN 1 AND 256
   OR p_request_key IS NULL OR p_request_key !~ '^[A-Za-z0-9._-]{16,128} The current due date is the highest version.
CREATE TABLE public.final_invoice_due_dates (
  final_invoice_id uuid NOT NULL REFERENCES public.final_invoices(id),
  version integer NOT NULL CHECK (version > 0),
  company_id uuid NOT NULL REFERENCES public.companies(id),
  due_date date NOT NULL,
  basis text NOT NULL CHECK (basis IN ('credit_days','commercial_version')),
  credit_days integer CHECK (credit_days IS NULL OR credit_days BETWEEN 0 AND 365),
  reason text NOT NULL CHECK (length(btrim(reason)) BETWEEN 1 AND 512),
  evidence_reference text NOT NULL CHECK (length(btrim(evidence_reference)) BETWEEN 1 AND 256),
  set_by uuid NOT NULL REFERENCES auth.users(id),
  set_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  request_key text NOT NULL CHECK (request_key ~ '^[A-Za-z0-9._-]{16,128}$'),
  PRIMARY KEY (final_invoice_id, version),
  UNIQUE (company_id, request_key),
  CHECK ((basis = 'credit_days') = (credit_days IS NOT NULL))
);
ALTER TABLE public.final_invoice_due_dates ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.final_invoice_due_dates FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER final_invoice_due_dates_immutable BEFORE UPDATE OR DELETE ON public.final_invoice_due_dates
  FOR EACH ROW EXECUTE FUNCTION public.prevent_finance_receipt_rewrite_v1();

-- A Finance exception that lets one reservation proceed despite overdue or unconfirmed receivables.
CREATE TABLE public.credit_policy_exceptions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id),
  final_invoice_id uuid NOT NULL REFERENCES public.final_invoices(id),
  kind text NOT NULL CHECK (kind = 'overdue_override'),
  reason text NOT NULL CHECK (length(btrim(reason)) BETWEEN 10 AND 512),
  evidence_reference text NOT NULL CHECK (length(btrim(evidence_reference)) BETWEEN 1 AND 256),
  granted_by uuid NOT NULL REFERENCES auth.users(id),
  granted_role text NOT NULL,
  granted_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  facts_snapshot jsonb NOT NULL
);
ALTER TABLE public.credit_policy_exceptions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.credit_policy_exceptions FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER credit_policy_exceptions_immutable BEFORE UPDATE OR DELETE ON public.credit_policy_exceptions
  FOR EACH ROW EXECUTE FUNCTION public.prevent_finance_receipt_rewrite_v1();

CREATE TABLE public.credit_exposure_reservations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id),
  final_invoice_id uuid NOT NULL REFERENCES public.final_invoices(id),
  order_id uuid NOT NULL REFERENCES public.orders(id),
  amount_minor bigint NOT NULL CHECK (amount_minor > 0),
  state text NOT NULL DEFAULT 'active' CHECK (state IN ('active','converted','released')),
  exception_id uuid REFERENCES public.credit_policy_exceptions(id),
  evidence_reference text NOT NULL CHECK (length(btrim(evidence_reference)) BETWEEN 1 AND 256),
  request_key text NOT NULL CHECK (request_key ~ '^[A-Za-z0-9._-]{16,128}$'),
  reserved_by uuid NOT NULL REFERENCES auth.users(id),
  reserved_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  -- The approved credit this reservation rests on can lapse. NULL means the underlying approval never expires.
  expires_at timestamptz,
  closed_by uuid REFERENCES auth.users(id),
  closed_at timestamptz,
  close_reason text,
  UNIQUE (company_id, request_key),
  CHECK ((state = 'active') = (closed_at IS NULL))
);
CREATE UNIQUE INDEX credit_exposure_reservations_one_active_uidx ON public.credit_exposure_reservations (final_invoice_id) WHERE state = 'active';
CREATE INDEX credit_exposure_reservations_company_idx ON public.credit_exposure_reservations (company_id, state);
ALTER TABLE public.credit_exposure_reservations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.credit_exposure_reservations FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.guard_credit_exposure_reservation_v1()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, public
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN RAISE EXCEPTION 'CREDIT_RESERVATION_DELETE_DENIED' USING ERRCODE = '55000'; END IF;
  IF NEW.id IS DISTINCT FROM OLD.id OR NEW.company_id IS DISTINCT FROM OLD.company_id OR NEW.final_invoice_id IS DISTINCT FROM OLD.final_invoice_id
     OR NEW.order_id IS DISTINCT FROM OLD.order_id OR NEW.amount_minor IS DISTINCT FROM OLD.amount_minor
     OR NEW.exception_id IS DISTINCT FROM OLD.exception_id OR NEW.request_key IS DISTINCT FROM OLD.request_key
     OR NEW.reserved_by IS DISTINCT FROM OLD.reserved_by OR NEW.reserved_at IS DISTINCT FROM OLD.reserved_at
     OR NEW.expires_at IS DISTINCT FROM OLD.expires_at THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_IDENTITY_IMMUTABLE' USING ERRCODE = '55000';
  END IF;
  IF NOT (OLD.state = 'active' AND NEW.state IN ('converted','released')) THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_TRANSITION_DENIED' USING ERRCODE = '55000';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.guard_credit_exposure_reservation_v1() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER credit_exposure_reservations_guard BEFORE UPDATE OR DELETE ON public.credit_exposure_reservations
  FOR EACH ROW EXECUTE FUNCTION public.guard_credit_exposure_reservation_v1();

-- What an issued invoice still owes in paise, from verified cash (net of reversals and variance already moved to
-- wallet) and applied wallet only. Approved credit is deliberately NOT subtracted: credit is not repayment.
CREATE FUNCTION public.final_invoice_unpaid_receivable_minor_v1(p_final_invoice_id uuid)
RETURNS bigint LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public
AS $$
DECLARE v_fi public.final_invoices%ROWTYPE; v_cash numeric; v_reversed numeric; v_moved numeric; v_wallet numeric;
BEGIN
  SELECT * INTO v_fi FROM public.final_invoices WHERE id = p_final_invoice_id AND status = 'ISSUED';
  IF NOT FOUND THEN RAISE EXCEPTION 'FINAL_INVOICE_NOT_FOUND' USING ERRCODE = 'P0001'; END IF;
  SELECT coalesce(sum(p.verified_amount), 0) INTO v_cash FROM public.order_payments p
   WHERE p.company_id = v_fi.company_id AND p.order_id = v_fi.order_id AND p.proforma_invoice_id = v_fi.proforma_invoice_id
     AND p.commercial_version_id = v_fi.commercial_version_id AND p.currency = v_fi.currency
     AND p.status = 'verified' AND coalesce(p.reversal_status, 'none') = 'none';
  SELECT coalesce(sum(l.amount_minor), 0)::numeric / 100 INTO v_reversed FROM public.finance_receipt_reversal_lines l
   WHERE l.proforma_invoice_id = v_fi.proforma_invoice_id;
  SELECT coalesce(sum(vc.amount_minor), 0)::numeric / 100 INTO v_moved FROM public.final_invoice_variance_credits vc
   WHERE vc.proforma_invoice_id = v_fi.proforma_invoice_id;
  SELECT coalesce(sum(w.amount), 0) INTO v_wallet FROM public.wallet_transactions w
   WHERE w.company_id = v_fi.company_id AND w.order_id = v_fi.order_id AND w.proforma_invoice_id = v_fi.proforma_invoice_id
     AND w.commercial_version_id = v_fi.commercial_version_id AND w.currency = v_fi.currency AND w.direction = 'debit'
     AND NOT EXISTS (SELECT 1 FROM public.wallet_transactions rr WHERE rr.reversal_of_id = w.id);
  RETURN greatest(0, round((v_fi.gross_total - public.invoice_cash_coverage_net_v1(v_cash, v_reversed, v_moved)
    - public.invoice_wallet_coverage_net_v1(v_cash, v_reversed, v_moved, v_wallet)) * 100))::bigint;
END;
$$;
REVOKE ALL ON FUNCTION public.final_invoice_unpaid_receivable_minor_v1(uuid) FROM PUBLIC, anon, authenticated, service_role;

-- An order's receivable counts as utilized exposure once it has physically dispatched (durable dispatch proof, which a
-- later change of clearance cannot undo) or while its latest dispatch clearance is GRANTED (a clearance commitment
-- before release, which returns capacity when revoked unused).
CREATE FUNCTION public.credit_invoice_counts_as_utilized_v1(p_order_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public
AS $$
  SELECT EXISTS (SELECT 1 FROM public.dispatch_proof_packets d WHERE d.order_id = p_order_id)
      OR EXISTS (
        SELECT 1 FROM public.finance_clearance_events e
         WHERE e.order_id = p_order_id AND e.clearance_type = 'DISPATCH' AND e.decision = 'GRANTED'
           AND NOT EXISTS (SELECT 1 FROM public.finance_clearance_events e2
                            WHERE e2.order_id = e.order_id AND e2.clearance_type = 'DISPATCH'
                              AND (e2.created_at, e2.id) > (e.created_at, e.id)));
$$;
REVOKE ALL ON FUNCTION public.credit_invoice_counts_as_utilized_v1(uuid) FROM PUBLIC, anon, authenticated, service_role;

-- Company-level facts. Internal: callers hold the company lock when they act on it.
CREATE FUNCTION public.credit_exposure_company_v1(p_company_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public
AS $$
DECLARE
  v_limit bigint; v_unpaid_dispatched bigint := 0; v_reserved bigint := 0; v_overdue integer := 0; v_unconfirmed integer := 0;
  v_today date := (statement_timestamp() AT TIME ZONE 'Asia/Kolkata')::date; v_due date; v_unpaid bigint; r record;
BEGIN
  SELECT coalesce(round(sum(cr.requested_amount) * 100), 0)::bigint INTO v_limit FROM public.credit_requests cr
   WHERE cr.company_id = p_company_id AND cr.credit_type = 'long_term_limit' AND cr.status = 'approved'
     AND (cr.expires_at IS NULL OR cr.expires_at > statement_timestamp());
  FOR r IN SELECT fi.id, fi.order_id FROM public.final_invoices fi WHERE fi.company_id = p_company_id AND fi.status = 'ISSUED'
  LOOP
    -- Exposure that has left the building or is committed by a live clearance; see credit_invoice_counts_as_utilized_v1.
    CONTINUE WHEN NOT public.credit_invoice_counts_as_utilized_v1(r.order_id);
    v_unpaid := public.final_invoice_unpaid_receivable_minor_v1(r.id);
    CONTINUE WHEN v_unpaid <= 0;
    v_unpaid_dispatched := v_unpaid_dispatched + v_unpaid;
    SELECT d.due_date INTO v_due FROM public.final_invoice_due_dates d WHERE d.final_invoice_id = r.id ORDER BY d.version DESC LIMIT 1;
    IF v_due IS NULL THEN v_unconfirmed := v_unconfirmed + 1; ELSIF v_due < v_today THEN v_overdue := v_overdue + 1; END IF;
  END LOOP;
  FOR r IN SELECT x.final_invoice_id, x.amount_minor FROM public.credit_exposure_reservations x
            WHERE x.company_id = p_company_id AND x.state = 'active'
              AND (x.expires_at IS NULL OR x.expires_at > statement_timestamp())
  LOOP
    v_reserved := v_reserved + least(r.amount_minor, public.final_invoice_unpaid_receivable_minor_v1(r.final_invoice_id));
  END LOOP;
  RETURN jsonb_build_object('company_id', p_company_id, 'sanctioned_limit_minor', v_limit,
    'unpaid_dispatched_credit_minor', v_unpaid_dispatched, 'active_reserved_minor', v_reserved,
    'headroom_minor', v_limit - v_unpaid_dispatched - v_reserved,
    'company_overdue_count', v_overdue, 'company_unconfirmed_due_dates', v_unconfirmed);
END;
$$;
REVOKE ALL ON FUNCTION public.credit_exposure_company_v1(uuid) FROM PUBLIC, anon, authenticated, service_role;

-- Invoice-level facts for settlement. Cheap while the rollout is disabled: company aggregates are added only when on.
CREATE FUNCTION public.credit_exposure_for_invoice_v1(p_final_invoice_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public
AS $$
DECLARE
  v_fi public.final_invoices%ROWTYPE; v_enabled boolean; v_unpaid bigint; v_credit bigint; v_due date; v_res public.credit_exposure_reservations%ROWTYPE;
  v_credit_expires timestamptz;
BEGIN
  SELECT * INTO v_fi FROM public.final_invoices WHERE id = p_final_invoice_id AND status = 'ISSUED';
  IF NOT FOUND THEN RAISE EXCEPTION 'FINAL_INVOICE_NOT_FOUND' USING ERRCODE = 'P0001'; END IF;
  v_enabled := coalesce((SELECT enabled FROM public.finance_credit_exposure_rollout WHERE singleton), false);
  v_unpaid := public.final_invoice_unpaid_receivable_minor_v1(p_final_invoice_id);
  SELECT CASE WHEN v_fi.currency = 'INR' THEN coalesce(round(sum(cr.requested_amount) * 100), 0)::bigint ELSE 0 END INTO v_credit
    FROM public.credit_requests cr
   WHERE cr.company_id = v_fi.company_id AND cr.order_id = v_fi.order_id AND cr.proforma_invoice_id = v_fi.proforma_invoice_id
     AND cr.commercial_version_id = v_fi.commercial_version_id AND cr.status = 'approved'
     AND (cr.expires_at IS NULL OR cr.expires_at > statement_timestamp());
  -- The reservation lapses with the earliest approval it rests on; it never lapses if any approval has no expiry.
  SELECT CASE WHEN count(*) FILTER (WHERE cr.expires_at IS NULL) > 0 THEN NULL ELSE min(cr.expires_at) END INTO v_credit_expires
    FROM public.credit_requests cr
   WHERE cr.company_id = v_fi.company_id AND cr.order_id = v_fi.order_id AND cr.proforma_invoice_id = v_fi.proforma_invoice_id
     AND cr.commercial_version_id = v_fi.commercial_version_id AND cr.status = 'approved'
     AND (cr.expires_at IS NULL OR cr.expires_at > statement_timestamp());
  SELECT d.due_date INTO v_due FROM public.final_invoice_due_dates d WHERE d.final_invoice_id = p_final_invoice_id ORDER BY d.version DESC LIMIT 1;
  SELECT * INTO v_res FROM public.credit_exposure_reservations WHERE final_invoice_id = p_final_invoice_id AND state = 'active'
     AND (expires_at IS NULL OR expires_at > statement_timestamp());
  RETURN jsonb_build_object('credit_gate_enabled', v_enabled, 'credit_is_repayment', false,
    'unpaid_receivable_minor', v_unpaid, 'approved_credit_minor', v_credit, 'credit_covered_minor', least(v_unpaid, v_credit),
    'credit_expires_at', v_credit_expires, 'invoice_counts_as_utilized', public.credit_invoice_counts_as_utilized_v1(v_fi.order_id),
    'due_date', v_due, 'due_date_confirmed', v_due IS NOT NULL,
    'active_reservation_minor', coalesce(v_res.amount_minor, 0), 'active_reservation_exception', v_res.exception_id IS NOT NULL)
    || CASE WHEN v_enabled THEN public.credit_exposure_company_v1(v_fi.company_id) ELSE '{}'::jsonb END;
END;
$$;
REVOKE ALL ON FUNCTION public.credit_exposure_for_invoice_v1(uuid) FROM PUBLIC, anon, authenticated, service_role;

-- Finance sets the authoritative due date: invoice_date plus sanctioned credit days, or an explicit commercial date.
CREATE FUNCTION public.set_final_invoice_due_date_v1(
  p_final_invoice_id uuid, p_due_date date, p_basis text, p_credit_days integer,
  p_reason text, p_evidence_reference text, p_idempotency_key text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_actor uuid := auth.uid(); v_role text; v_fi public.final_invoices%ROWTYPE; v_prior public.final_invoice_due_dates%ROWTYPE; v_version integer;
  v_latest public.final_invoice_due_dates%ROWTYPE;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'FINAL_INVOICE_DUE_DATE_APPROVER_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_final_invoice_id IS NULL OR p_due_date IS NULL OR p_basis IS NULL OR p_basis NOT IN ('credit_days','commercial_version')
     OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 512
     OR p_evidence_reference IS NULL OR length(btrim(p_evidence_reference)) NOT BETWEEN 1 AND 256
     OR p_idempotency_key IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9._-]{16,128}$'
     OR (p_basis = 'credit_days' AND (p_credit_days IS NULL OR p_credit_days NOT BETWEEN 0 AND 365))
     OR (p_basis = 'commercial_version' AND p_credit_days IS NOT NULL) THEN
    RAISE EXCEPTION 'FINAL_INVOICE_DUE_DATE_EVIDENCE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_fi FROM public.final_invoices WHERE id = p_final_invoice_id AND status = 'ISSUED';
  IF NOT FOUND THEN RAISE EXCEPTION 'FINAL_INVOICE_NOT_FOUND' USING ERRCODE = 'P0001'; END IF;
  IF (p_basis = 'credit_days' AND p_due_date <> v_fi.invoice_date + p_credit_days)
     OR (p_basis = 'commercial_version' AND (p_due_date < v_fi.invoice_date OR p_due_date > v_fi.invoice_date + 365)) THEN
    RAISE EXCEPTION 'FINAL_INVOICE_DUE_DATE_INVALID' USING ERRCODE = '22023';
  END IF;
  PERFORM public.lock_finance_dispatch_eligibility_company_v1(v_fi.company_id);
  SELECT * INTO v_prior FROM public.final_invoice_due_dates WHERE company_id = v_fi.company_id AND request_key = p_idempotency_key;
  IF FOUND THEN
    IF v_prior.final_invoice_id IS DISTINCT FROM p_final_invoice_id OR v_prior.due_date IS DISTINCT FROM p_due_date
       OR v_prior.basis IS DISTINCT FROM p_basis OR v_prior.credit_days IS DISTINCT FROM p_credit_days OR v_prior.set_by IS DISTINCT FROM v_actor THEN
      RAISE EXCEPTION 'FINAL_INVOICE_DUE_DATE_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN jsonb_build_object('final_invoice_id', p_final_invoice_id, 'version', v_prior.version, 'due_date', v_prior.due_date, 'already_applied', true);
  END IF;
  -- Moving a due date later can take an overdue invoice out of the credit block, so only an approver other than the one
  -- who set the date it replaces may extend it. NOTE: no sanctioned credit-term source exists in the schema yet, so
  -- the first version cannot be bound to a sanctioned term here; that binding is an activation prerequisite.
  SELECT * INTO v_latest FROM public.final_invoice_due_dates WHERE final_invoice_id = p_final_invoice_id ORDER BY version DESC LIMIT 1;
  IF FOUND AND p_due_date > v_latest.due_date AND v_latest.set_by = v_actor THEN
    RAISE EXCEPTION 'FINAL_INVOICE_DUE_DATE_EXTENSION_INDEPENDENT_APPROVER_REQUIRED' USING ERRCODE = '42501';
  END IF;
  SELECT coalesce(max(version), 0) + 1 INTO v_version FROM public.final_invoice_due_dates WHERE final_invoice_id = p_final_invoice_id;
  INSERT INTO public.final_invoice_due_dates(final_invoice_id, version, company_id, due_date, basis, credit_days, reason, evidence_reference, set_by, request_key)
  VALUES (p_final_invoice_id, v_version, v_fi.company_id, p_due_date, p_basis, p_credit_days, btrim(p_reason), btrim(p_evidence_reference), v_actor, p_idempotency_key);
  RETURN jsonb_build_object('final_invoice_id', p_final_invoice_id, 'version', v_version, 'due_date', p_due_date, 'already_applied', false);
END;
$$;
REVOKE ALL ON FUNCTION public.set_final_invoice_due_date_v1(uuid,date,text,integer,text,text,text) FROM PUBLIC, anon, authenticated, service_role;

-- Atomic reservation of revolving credit exposure for the part of an invoice that approved credit carries to dispatch.
-- Takes the same company lock as dispatch clearance, so two reservations or a reservation and a clearance serialise.
-- The limit is never bypassable; overdue or unconfirmed-due-date receivables block unless a governed exception is given.
CREATE FUNCTION public.reserve_credit_exposure_v1(
  p_final_invoice_id uuid, p_evidence_reference text, p_idempotency_key text, p_overdue_exception_reason text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_actor uuid := auth.uid(); v_role text; v_fi public.final_invoices%ROWTYPE; v_prior public.credit_exposure_reservations%ROWTYPE;
  v_exposure jsonb; v_covered bigint; v_blocking integer; v_exception uuid; v_id uuid; v_reason text := nullif(btrim(p_overdue_exception_reason), '');
  v_expires timestamptz;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_APPROVER_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_final_invoice_id IS NULL OR p_evidence_reference IS NULL OR length(btrim(p_evidence_reference)) NOT BETWEEN 1 AND 256
     OR p_idempotency_key IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9._-]{16,128}$'
     OR (v_reason IS NOT NULL AND length(v_reason) NOT BETWEEN 10 AND 512) THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_EVIDENCE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_fi FROM public.final_invoices WHERE id = p_final_invoice_id AND status = 'ISSUED';
  IF NOT FOUND THEN RAISE EXCEPTION 'FINAL_INVOICE_NOT_FOUND' USING ERRCODE = 'P0001'; END IF;
  PERFORM public.lock_finance_dispatch_eligibility_v1(v_fi.order_id);
  PERFORM public.lock_finance_dispatch_eligibility_company_v1(v_fi.company_id);
  SELECT * INTO v_prior FROM public.credit_exposure_reservations WHERE company_id = v_fi.company_id AND request_key = p_idempotency_key;
  IF FOUND THEN
    IF v_prior.final_invoice_id IS DISTINCT FROM p_final_invoice_id OR v_prior.reserved_by IS DISTINCT FROM v_actor THEN
      RAISE EXCEPTION 'CREDIT_RESERVATION_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN jsonb_build_object('reservation_id', v_prior.id, 'amount_minor', v_prior.amount_minor, 'state', v_prior.state, 'already_applied', true);
  END IF;
  -- A reservation whose approval has lapsed cannot fund clearance, so it is closed (audit row kept) before it can block
  -- this or any other reservation for the company.
  UPDATE public.credit_exposure_reservations
     SET state = 'released', closed_by = v_actor, closed_at = statement_timestamp(),
         close_reason = 'Expired with the credit approval it was reserved against'
   WHERE company_id = v_fi.company_id AND state = 'active' AND expires_at IS NOT NULL AND expires_at <= statement_timestamp();
  IF EXISTS (SELECT 1 FROM public.credit_exposure_reservations WHERE final_invoice_id = p_final_invoice_id AND state = 'active') THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_ALREADY_ACTIVE' USING ERRCODE = '55000';
  END IF;
  v_exposure := public.credit_exposure_company_v1(v_fi.company_id) || public.credit_exposure_for_invoice_v1(p_final_invoice_id);
  v_expires := nullif(v_exposure ->> 'credit_expires_at', '')::timestamptz;
  v_covered := (v_exposure ->> 'credit_covered_minor')::bigint;
  IF v_covered <= 0 THEN RAISE EXCEPTION 'CREDIT_RESERVATION_NOT_REQUIRED' USING ERRCODE = '55000'; END IF;
  -- An invoice already counted as utilized (dispatched, or under a live clearance) is charged through its receivable;
  -- reserving it as well would charge the same credit twice.
  IF public.credit_invoice_counts_as_utilized_v1(v_fi.order_id) THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_INVOICE_ALREADY_UTILIZED' USING ERRCODE = '55000';
  END IF;
  IF (v_exposure ->> 'sanctioned_limit_minor')::bigint <= 0 THEN RAISE EXCEPTION 'CREDIT_NOT_SANCTIONED' USING ERRCODE = '55000'; END IF;
  IF (v_exposure ->> 'headroom_minor')::bigint < v_covered THEN RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED' USING ERRCODE = '55000'; END IF;
  v_blocking := (v_exposure ->> 'company_overdue_count')::integer + (v_exposure ->> 'company_unconfirmed_due_dates')::integer;
  IF v_blocking > 0 THEN
    IF v_reason IS NULL THEN RAISE EXCEPTION 'CREDIT_OVERDUE_BLOCK' USING ERRCODE = '55000'; END IF;
    INSERT INTO public.credit_policy_exceptions(company_id, final_invoice_id, kind, reason, evidence_reference, granted_by, granted_role, facts_snapshot)
    VALUES (v_fi.company_id, p_final_invoice_id, 'overdue_override', v_reason, btrim(p_evidence_reference), v_actor, v_role, v_exposure)
    RETURNING id INTO v_exception;
  END IF;
  INSERT INTO public.credit_exposure_reservations(company_id, final_invoice_id, order_id, amount_minor, exception_id, evidence_reference, request_key, reserved_by, expires_at)
  VALUES (v_fi.company_id, p_final_invoice_id, v_fi.order_id, v_covered, v_exception, btrim(p_evidence_reference), p_idempotency_key, v_actor, v_expires)
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('reservation_id', v_id, 'amount_minor', v_covered, 'state', 'active', 'exception_id', v_exception,
    'expires_at', v_expires, 'already_applied', false);
END;
$$;
REVOKE ALL ON FUNCTION public.reserve_credit_exposure_v1(uuid,text,text,text) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.release_credit_exposure_v1(p_reservation_id uuid, p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_actor uuid := auth.uid(); v_role text; v_res public.credit_exposure_reservations%ROWTYPE;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_APPROVER_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_reservation_id IS NULL OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 512 THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_EVIDENCE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_res FROM public.credit_exposure_reservations WHERE id = p_reservation_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'CREDIT_RESERVATION_NOT_FOUND' USING ERRCODE = 'P0002'; END IF;
  PERFORM public.lock_finance_dispatch_eligibility_company_v1(v_res.company_id);
  SELECT * INTO v_res FROM public.credit_exposure_reservations WHERE id = p_reservation_id FOR UPDATE;
  IF v_res.state = 'released' AND v_res.closed_by = v_actor AND v_res.close_reason = btrim(p_reason) THEN
    RETURN jsonb_build_object('reservation_id', p_reservation_id, 'state', 'released', 'already_applied', true);
  END IF;
  IF v_res.state <> 'active' THEN RAISE EXCEPTION 'CREDIT_RESERVATION_TRANSITION_DENIED' USING ERRCODE = '55000'; END IF;
  UPDATE public.credit_exposure_reservations SET state = 'released', closed_by = v_actor, closed_at = statement_timestamp(), close_reason = btrim(p_reason)
   WHERE id = p_reservation_id;
  RETURN jsonb_build_object('reservation_id', p_reservation_id, 'state', 'released', 'already_applied', false);
END;
$$;
REVOKE ALL ON FUNCTION public.release_credit_exposure_v1(uuid,text) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.list_credit_exposure_v1(p_company_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_actor uuid := auth.uid(); v_role text;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','FINANCE_EXEC','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'CREDIT_EXPOSURE_FINANCE_REQUIRED' USING ERRCODE = '42501';
  END IF;
  RETURN jsonb_build_object('gate_enabled', coalesce((SELECT enabled FROM public.finance_credit_exposure_rollout WHERE singleton), false),
    'credit_is_repayment', false, 'exposure', public.credit_exposure_company_v1(p_company_id),
    'reservations', coalesce((SELECT jsonb_agg(jsonb_build_object('reservation_id', x.id, 'final_invoice_id', x.final_invoice_id,
        'amount_minor', x.amount_minor, 'state', x.state, 'has_exception', x.exception_id IS NOT NULL, 'reserved_at', x.reserved_at,
        'expires_at', x.expires_at)
        ORDER BY x.reserved_at DESC, x.id) FROM (SELECT * FROM public.credit_exposure_reservations WHERE company_id = p_company_id
        ORDER BY reserved_at DESC, id LIMIT 50) x), '[]'::jsonb));
END;
$$;
REVOKE ALL ON FUNCTION public.list_credit_exposure_v1(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.list_credit_exposure_v1(uuid) TO authenticated;

-- Settlement facts now carry the credit exposure facts. All previous keys are unchanged.
CREATE OR REPLACE FUNCTION public.get_final_settlement_facts_v1(p_final_invoice_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path=pg_catalog,public,auth
AS $$
DECLARE v_invoice public.final_invoices%rowtype; v_payment jsonb; v_verified numeric; v_wallet numeric; v_credit numeric; v_net numeric; v_excess numeric; v_exposure jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_internal_staff(auth.uid()) THEN RAISE EXCEPTION 'FINAL_SETTLEMENT_INTERNAL_ONLY' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_invoice FROM public.final_invoices WHERE id=p_final_invoice_id AND status='ISSUED';
  IF NOT FOUND THEN RAISE EXCEPTION 'FINAL_INVOICE_NOT_FOUND' USING ERRCODE='P0001'; END IF;
  v_payment:=public.get_order_payment_facts_v1(v_invoice.proforma_invoice_id);
  v_verified:=coalesce((v_payment->>'verified_total')::numeric,0);
  SELECT coalesce(sum(amount),0) INTO v_wallet FROM public.wallet_transactions
   WHERE order_id=v_invoice.order_id AND proforma_invoice_id=v_invoice.proforma_invoice_id
     AND commercial_version_id=v_invoice.commercial_version_id AND direction='debit';
  -- Variance already credited back to wallet that verified cash could not carry came out of applied wallet.
  v_wallet:=greatest(0,v_wallet-coalesce((v_payment->>'variance_moved_from_wallet')::numeric,0));
  SELECT coalesce(sum(requested_amount),0) INTO v_credit FROM public.credit_requests
   WHERE order_id=v_invoice.order_id AND proforma_invoice_id=v_invoice.proforma_invoice_id
     AND commercial_version_id=v_invoice.commercial_version_id AND status='approved'
     AND (expires_at IS NULL OR expires_at>statement_timestamp());
  v_net:=greatest(0,round(v_invoice.gross_total-v_verified-v_wallet-v_credit,2));
  v_excess:=greatest(0,round(v_verified+v_wallet+v_credit-v_invoice.gross_total,2));
  v_exposure:=public.credit_exposure_for_invoice_v1(v_invoice.id);
  RETURN jsonb_build_object('final_invoice_id',v_invoice.id,'order_id',v_invoice.order_id,'pi_id',v_invoice.proforma_invoice_id,
    'commercial_version_id',v_invoice.commercial_version_id,'invoice_gross_total',v_invoice.gross_total,
    'verified_payment_total',v_verified,'wallet_applied_total',v_wallet,'approved_credit_total',v_credit,
    'net_due',v_net,'excess_coverage',v_excess,'settled_for_dispatch',(v_net<=0.01),'payment_facts',v_payment,
    'credit_exposure',v_exposure,'facts_as_of',statement_timestamp(),'settlement_facts_only',true);
END;
$$;


-- Dispatch clearance: when the rollout is enabled and approved credit carries part of the balance, GRANTED needs an
-- active reservation covering it, no unexcepted overdue receivable and headroom; the reservation is then converted.
CREATE OR REPLACE FUNCTION public.decide_finance_dispatch_clearance_v1(
  p_final_invoice_id uuid,
  p_decision text,
  p_reason text,
  p_evidence_reference text,
  p_correlation_id text,
  p_idempotency_key text,
  p_actor_id uuid DEFAULT auth.uid()
) RETURNS TABLE(clearance_event_id uuid,decision text,already_decided boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public,auth,extensions
AS $$
DECLARE v_actor uuid:=coalesce(p_actor_id,auth.uid()); v_role text; v_decision text:=upper(btrim(coalesce(p_decision,'')));
  v_invoice public.final_invoices%rowtype; v_settlement jsonb; v_eway public.eway_bill_evidence%rowtype;
  v_latest public.finance_clearance_events%rowtype; v_existing public.finance_clearance_idempotency%rowtype;
  v_event public.finance_clearance_events%rowtype; v_operation text; v_fingerprint text; v_response jsonb;
  v_res public.credit_exposure_reservations%rowtype; v_exposure jsonb; v_credit_minor bigint;
BEGIN
  v_role:=public.assert_finance_clearance_actor_v1(v_actor);
  IF v_decision NOT IN('GRANTED','DENIED','REVOKED') OR length(btrim(coalesce(p_reason,'')))<5
     OR nullif(btrim(p_evidence_reference),'') IS NULL OR nullif(btrim(p_correlation_id),'') IS NULL OR nullif(btrim(p_idempotency_key),'') IS NULL THEN
    RAISE EXCEPTION 'FINANCE_DISPATCH_CLEARANCE_EVIDENCE_REQUIRED' USING ERRCODE='P0001';
  END IF;
  SELECT * INTO v_invoice FROM public.final_invoices WHERE id=p_final_invoice_id AND status='ISSUED';
  IF NOT FOUND THEN RAISE EXCEPTION 'FINAL_INVOICE_NOT_FOUND' USING ERRCODE='P0001'; END IF;
  PERFORM public.lock_finance_dispatch_eligibility_v1(v_invoice.order_id);
  PERFORM public.lock_finance_dispatch_eligibility_company_v1(v_invoice.company_id);
  PERFORM public.assert_active_operations_clearance_v1(v_invoice.order_id);
  v_settlement:=public.get_final_settlement_facts_v1(p_final_invoice_id);
  SELECT * INTO v_eway FROM public.eway_bill_evidence WHERE final_invoice_id=p_final_invoice_id ORDER BY created_at DESC LIMIT 1;

  SELECT * INTO v_latest FROM public.finance_clearance_events e
   WHERE e.order_id=v_invoice.order_id AND e.clearance_type='DISPATCH' ORDER BY e.created_at DESC,e.id DESC LIMIT 1;
  IF v_decision='GRANTED' THEN
    IF coalesce((v_settlement->>'settled_for_dispatch')::boolean,false) IS NOT TRUE THEN
      RAISE EXCEPTION 'FINANCE_DISPATCH_CLEARANCE_BALANCE_OUTSTANDING' USING ERRCODE='55000';
    END IF;
    IF v_eway.id IS NULL OR v_eway.status NOT IN('VALIDATED','NOT_REQUIRED')
       OR (v_eway.status='VALIDATED' AND v_eway.valid_until IS NOT NULL AND v_eway.valid_until<=statement_timestamp()) THEN
      RAISE EXCEPTION 'FINANCE_DISPATCH_CLEARANCE_EWAY_REQUIRED' USING ERRCODE='55000';
    END IF;
  END IF;
  IF v_decision='REVOKED' AND (v_latest.id IS NULL OR v_latest.decision<>'GRANTED') THEN
    RAISE EXCEPTION 'FINANCE_DISPATCH_CLEARANCE_NOT_ACTIVE' USING ERRCODE='55000';
  END IF;

  v_operation:=CASE v_decision WHEN 'GRANTED' THEN 'GRANT_DISPATCH' WHEN 'DENIED' THEN 'DENY_DISPATCH' ELSE 'REVOKE_DISPATCH' END;
  v_fingerprint:=encode(extensions.digest(jsonb_build_object('operation',v_operation,'final_invoice_id',p_final_invoice_id,
    'reason',btrim(p_reason),'evidence_reference',btrim(p_evidence_reference),'correlation_id',btrim(p_correlation_id),
    -- Canonical settlement for the fingerprint: the keys this change family added (credit exposure, variance and reversal
    -- netting inside payment facts) are excluded, so a retry of a decision stored before the upgrade still replays
    -- while a changed evidence, amount or payment still conflicts.
    'settlement',jsonb_set(v_settlement-'facts_as_of'-'credit_exposure','{payment_facts}',
      (v_settlement->'payment_facts')-'variance_moved_to_wallet'-'variance_moved_from_wallet'-'reversed_receipts'),
    'eway_evidence_id',v_eway.id)::text,'sha256'),'hex');
  SELECT * INTO v_existing FROM public.finance_clearance_idempotency WHERE idempotency_key=btrim(p_idempotency_key) FOR UPDATE;
  IF FOUND THEN
    IF v_existing.actor_id IS DISTINCT FROM v_actor OR v_existing.request_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION 'FINANCE_CLEARANCE_IDEMPOTENCY_CONFLICT' USING ERRCODE='23505';
    END IF;
    RETURN QUERY SELECT v_existing.clearance_event_id,(v_existing.response->>'decision')::text,true; RETURN;
  END IF;

  -- Any active reservation for this invoice is settled by a grant: converted when the grant uses credit, released when
  -- verified funds already cover dispatch (or the approval lapsed), so it cannot be counted again next to the receivable.
  IF v_decision='GRANTED' THEN
    v_exposure:=v_settlement->'credit_exposure';
    v_credit_minor:=coalesce((v_exposure->>'credit_covered_minor')::bigint,0);
    SELECT * INTO v_res FROM public.credit_exposure_reservations WHERE final_invoice_id=p_final_invoice_id AND state='active' FOR UPDATE;
  END IF;
  -- Revolving credit gate (rollout-controlled). Runs after the idempotent replay, so replays stay stable.
  IF v_decision='GRANTED' AND coalesce((SELECT r.enabled FROM public.finance_credit_exposure_rollout r WHERE r.singleton),false) THEN
    IF v_credit_minor>0 THEN
      IF v_res.id IS NULL OR v_res.amount_minor<v_credit_minor
         OR (v_res.expires_at IS NOT NULL AND v_res.expires_at<=statement_timestamp()) THEN
        RAISE EXCEPTION 'FINANCE_DISPATCH_CLEARANCE_CREDIT_RESERVATION_REQUIRED' USING ERRCODE='55000';
      END IF;
      IF coalesce((v_exposure->>'company_overdue_count')::integer,0)+coalesce((v_exposure->>'company_unconfirmed_due_dates')::integer,0)>0
         AND v_res.exception_id IS NULL THEN
        RAISE EXCEPTION 'FINANCE_DISPATCH_CLEARANCE_OVERDUE_BLOCK' USING ERRCODE='55000';
      END IF;
      IF coalesce((v_exposure->>'headroom_minor')::bigint,-1)<0 THEN
        RAISE EXCEPTION 'FINANCE_DISPATCH_CLEARANCE_CREDIT_LIMIT_EXCEEDED' USING ERRCODE='55000';
      END IF;
    END IF;
  END IF;

  INSERT INTO public.finance_clearance_events(order_id,company_id,proforma_invoice_id,commercial_version_id,clearance_type,decision,
    commercial_value,required_advance,verified_payment_amount,wallet_applied_amount,approved_credit_amount,covered_amount,
    reason,evidence_reference,actor_id,actor_role,source_channel,source_reference,correlation_id,idempotency_key,facts_snapshot)
  VALUES(v_invoice.order_id,v_invoice.company_id,v_invoice.proforma_invoice_id,v_invoice.commercial_version_id,'DISPATCH',v_decision,
    v_invoice.gross_total,0,(v_settlement->>'verified_payment_total')::numeric,(v_settlement->>'wallet_applied_total')::numeric,
    (v_settlement->>'approved_credit_total')::numeric,
    (v_settlement->>'verified_payment_total')::numeric+(v_settlement->>'wallet_applied_total')::numeric+(v_settlement->>'approved_credit_total')::numeric,
    btrim(p_reason),btrim(p_evidence_reference),v_actor,v_role,'FINANCE',p_final_invoice_id::text,btrim(p_correlation_id),btrim(p_idempotency_key),
    jsonb_build_object('final_invoice_id',p_final_invoice_id,'settlement',v_settlement,'eway_evidence_id',v_eway.id,'dispatch_release_mutated',false))
  RETURNING * INTO v_event;
  IF v_res.id IS NOT NULL THEN
    IF v_credit_minor>0 AND (v_res.expires_at IS NULL OR v_res.expires_at>statement_timestamp()) THEN
      UPDATE public.credit_exposure_reservations SET state='converted',closed_by=v_actor,closed_at=statement_timestamp(),close_reason='Converted by dispatch clearance' WHERE id=v_res.id;
    ELSE
      UPDATE public.credit_exposure_reservations SET state='released',closed_by=v_actor,closed_at=statement_timestamp(),
        close_reason='Released by dispatch clearance: verified funds cover dispatch or the credit approval lapsed' WHERE id=v_res.id;
    END IF;
  END IF;
  v_response:=jsonb_build_object('clearance_event_id',v_event.id,'decision',v_event.decision,'clearance_type','DISPATCH','order_id',v_invoice.order_id);
  INSERT INTO public.finance_clearance_idempotency(idempotency_key,operation,request_fingerprint,clearance_event_id,actor_id,response)
  VALUES(btrim(p_idempotency_key),v_operation,v_fingerprint,v_event.id,v_actor,v_response);
  RETURN QUERY SELECT v_event.id,v_event.decision,false;
END;
$$;


-- Repayment review keeps credit separate from cash and wallet. It now nets receipt reversals and variance already
-- moved to wallet, and reports the authoritative due date instead of an always-false confirmation flag.
CREATE OR REPLACE FUNCTION public.get_company_repayment_review_v1(p_company_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,public,auth
AS $$
DECLARE v_role text; v_rows jsonb; v_company public.companies%ROWTYPE;
BEGIN
 v_role:=public.assert_credit_actor_v1(auth.uid(),'SHORT_TERM');
 IF v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','FINANCE_EXEC','ADMIN','SUPER_ADMIN','OWNER') THEN
   RAISE EXCEPTION 'REPAYMENT_REVIEW_FINANCE_REQUIRED' USING ERRCODE='42501';
 END IF;
 SELECT * INTO v_company FROM public.companies WHERE id=p_company_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'REPAYMENT_REVIEW_COMPANY_NOT_FOUND' USING ERRCODE='P0002'; END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object(
   'invoice_id',q.id,'order_id',q.order_id,'invoice_number',q.invoice_number,'invoice_date',q.invoice_date,'currency',q.currency,
   'gross_minor',round(q.gross_total*100)::bigint,'cash_verified_minor',round(q.cash_verified*100)::bigint,
   'wallet_applied_minor',round(q.wallet_applied*100)::bigint,'approved_credit_minor',round(q.approved_credit*100)::bigint,
   'unpaid_before_adjustments_minor',round(greatest(0,q.gross_total-q.cash_verified-q.wallet_applied)*100)::bigint,
   'adjustment_count',q.adjustment_count,'ambiguous_invoice_binding',q.ambiguous_invoice_binding,
   'due_date_confirmed',EXISTS(SELECT 1 FROM public.final_invoice_due_dates d WHERE d.final_invoice_id=q.id),
   'due_date',(SELECT d.due_date FROM public.final_invoice_due_dates d WHERE d.final_invoice_id=q.id ORDER BY d.version DESC LIMIT 1)
 ) ORDER BY q.invoice_date,q.id),'[]'::jsonb) INTO v_rows
 FROM (
   SELECT x.*,
    public.invoice_cash_coverage_net_v1(x.cash_raw, x.reversed_amt, x.moved_amt) AS cash_verified,
    public.invoice_wallet_coverage_net_v1(x.cash_raw, x.reversed_amt, x.moved_amt, x.wallet_raw) AS wallet_applied
   FROM (
   SELECT fi.*,
    coalesce((SELECT sum(p.verified_amount) FROM public.order_payments p
      WHERE p.company_id=fi.company_id AND p.order_id=fi.order_id AND p.proforma_invoice_id=fi.proforma_invoice_id
        AND p.commercial_version_id=fi.commercial_version_id AND p.currency=fi.currency
        AND p.status='verified' AND coalesce(p.reversal_status,'none')='none'),0) AS cash_raw,
    coalesce((SELECT sum(l.amount_minor) FROM public.finance_receipt_reversal_lines l WHERE l.proforma_invoice_id=fi.proforma_invoice_id),0)::numeric/100 AS reversed_amt,
    coalesce((SELECT sum(vc.amount_minor) FROM public.final_invoice_variance_credits vc WHERE vc.proforma_invoice_id=fi.proforma_invoice_id),0)::numeric/100 AS moved_amt,
    coalesce((SELECT sum(w.amount) FROM public.wallet_transactions w
      WHERE w.company_id=fi.company_id AND w.order_id=fi.order_id AND w.proforma_invoice_id=fi.proforma_invoice_id
        AND w.commercial_version_id=fi.commercial_version_id AND w.currency=fi.currency AND w.direction='debit'
        AND NOT EXISTS(SELECT 1 FROM public.wallet_transactions rr WHERE rr.reversal_of_id=w.id)),0) AS wallet_raw,
    CASE WHEN fi.currency='INR' THEN coalesce((SELECT sum(cr.requested_amount) FROM public.credit_requests cr
      WHERE cr.company_id=fi.company_id AND cr.order_id=fi.order_id AND cr.proforma_invoice_id=fi.proforma_invoice_id
        AND cr.commercial_version_id=fi.commercial_version_id AND cr.status='approved'
        AND (cr.expires_at IS NULL OR cr.expires_at>statement_timestamp())),0) ELSE 0 END AS approved_credit,
    (SELECT count(*) FROM public.commercial_adjustments a WHERE a.final_invoice_id=fi.id) AS adjustment_count,
    EXISTS(SELECT 1 FROM public.final_invoices f2 WHERE f2.id<>fi.id AND f2.proforma_invoice_id=fi.proforma_invoice_id
      AND f2.status='ISSUED') AS ambiguous_invoice_binding
   FROM public.final_invoices fi WHERE fi.company_id=p_company_id AND fi.status='ISSUED'
   ORDER BY fi.invoice_date DESC,fi.id LIMIT 100
   ) x
 ) q;
 RETURN jsonb_build_object('contract','OA-FIN-PAY-002','company_id',p_company_id,
   'credit_is_repayment',false,'auto_credit_authorization_ready',false,'review_only',true,
   'credit_exposure_gate_enabled',coalesce((SELECT r.enabled FROM public.finance_credit_exposure_rollout r WHERE r.singleton),false),
   'truncated', (SELECT count(*)>100 FROM public.final_invoices fi WHERE fi.company_id=p_company_id AND fi.status='ISSUED'),
   'rows',v_rows,'facts_as_of',statement_timestamp());
END;
$$;

 THEN
   RAISE EXCEPTION 'CREDIT_TERM_EVIDENCE_REQUIRED' USING ERRCODE='22023';
 END IF;
 SELECT * INTO v_fi FROM public.final_invoices WHERE id=p_final_invoice_id AND status='ISSUED';
 IF NOT FOUND THEN RAISE EXCEPTION 'FINAL_INVOICE_NOT_FOUND' USING ERRCODE='P0001'; END IF;
 PERFORM public.lock_finance_dispatch_eligibility_company_v1(v_fi.company_id);
 SELECT * INTO v_prior FROM public.final_invoice_credit_term_proposals WHERE company_id=v_fi.company_id AND request_key=p_request_key;
 IF FOUND THEN
   IF v_prior.final_invoice_id IS DISTINCT FROM p_final_invoice_id OR v_prior.commercial_version_id IS DISTINCT FROM v_fi.commercial_version_id
    OR v_prior.credit_days IS DISTINCT FROM p_credit_days OR v_prior.proposed_by IS DISTINCT FROM v_actor
    OR v_prior.reason IS DISTINCT FROM btrim(p_reason) OR v_prior.evidence_reference IS DISTINCT FROM btrim(p_evidence_reference) THEN
      RAISE EXCEPTION 'CREDIT_TERM_IDEMPOTENCY_CONFLICT' USING ERRCODE='23505';
   END IF;
   RETURN v_prior.id;
 END IF;
 SELECT coalesce(max(version),0)+1 INTO v_version FROM public.final_invoice_credit_term_proposals WHERE final_invoice_id=p_final_invoice_id;
 INSERT INTO public.final_invoice_credit_term_proposals(final_invoice_id,company_id,commercial_version_id,version,credit_days,reason,evidence_reference,proposed_by,request_key)
 VALUES(p_final_invoice_id,v_fi.company_id,v_fi.commercial_version_id,v_version,p_credit_days,btrim(p_reason),btrim(p_evidence_reference),v_actor,p_request_key)
 RETURNING id INTO v_id;
 RETURN v_id;
END;
$;
REVOKE ALL ON FUNCTION public.propose_final_invoice_credit_term_v1(uuid,integer,text,text,text) FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.approve_final_invoice_credit_term_v1(
 p_proposal_id uuid,p_reason text,p_evidence_reference text
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public,auth
AS $
DECLARE v_actor uuid:=auth.uid(); v_role text; v_proposal public.final_invoice_credit_term_proposals%ROWTYPE;
 v_prior public.final_invoice_credit_term_approvals%ROWTYPE;
BEGIN
 v_role:=public.assert_credit_actor_v1(v_actor,'LONG_TERM');
 IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('OWNER','ADMIN','SUPER_ADMIN') THEN
   RAISE EXCEPTION 'CREDIT_TERM_APPROVER_REQUIRED' USING ERRCODE='42501';
 END IF;
 IF p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 512 OR p_evidence_reference IS NULL
   OR length(btrim(p_evidence_reference)) NOT BETWEEN 1 AND 256 THEN
   RAISE EXCEPTION 'CREDIT_TERM_EVIDENCE_REQUIRED' USING ERRCODE='22023';
 END IF;
 SELECT * INTO v_proposal FROM public.final_invoice_credit_term_proposals WHERE id=p_proposal_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'CREDIT_TERM_PROPOSAL_NOT_FOUND' USING ERRCODE='P0002'; END IF;
 PERFORM public.lock_finance_dispatch_eligibility_company_v1(v_proposal.company_id);
 IF v_proposal.proposed_by=v_actor THEN RAISE EXCEPTION 'CREDIT_TERM_INDEPENDENT_APPROVER_REQUIRED' USING ERRCODE='42501'; END IF;
 SELECT * INTO v_prior FROM public.final_invoice_credit_term_approvals WHERE proposal_id=p_proposal_id;
 IF FOUND THEN
   IF v_prior.approved_by IS DISTINCT FROM v_actor OR v_prior.reason IS DISTINCT FROM btrim(p_reason)
     OR v_prior.evidence_reference IS DISTINCT FROM btrim(p_evidence_reference) THEN
     RAISE EXCEPTION 'CREDIT_TERM_APPROVAL_CONFLICT' USING ERRCODE='23505';
   END IF;
   RETURN p_proposal_id;
 END IF;
 IF NOT EXISTS(SELECT 1 FROM public.final_invoices fi WHERE fi.id=v_proposal.final_invoice_id AND fi.company_id=v_proposal.company_id
   AND fi.commercial_version_id=v_proposal.commercial_version_id AND fi.status='ISSUED')
   OR EXISTS(SELECT 1 FROM public.final_invoice_credit_term_proposals p WHERE p.final_invoice_id=v_proposal.final_invoice_id AND p.version>v_proposal.version) THEN
   RAISE EXCEPTION 'CREDIT_TERM_PROPOSAL_STALE' USING ERRCODE='40001';
 END IF;
 INSERT INTO public.final_invoice_credit_term_approvals(proposal_id,approved_by,reason,evidence_reference)
 VALUES(p_proposal_id,v_actor,btrim(p_reason),btrim(p_evidence_reference));
 RETURN p_proposal_id;
END;
$;
REVOKE ALL ON FUNCTION public.approve_final_invoice_credit_term_v1(uuid,text,text) FROM PUBLIC,anon,authenticated,service_role;

-- Authoritative invoice due dates, versioned and append-only. The current due date is the highest version.
CREATE TABLE public.final_invoice_due_dates (
  final_invoice_id uuid NOT NULL REFERENCES public.final_invoices(id),
  version integer NOT NULL CHECK (version > 0),
  company_id uuid NOT NULL REFERENCES public.companies(id),
  due_date date NOT NULL,
  basis text NOT NULL CHECK (basis IN ('credit_days','commercial_version')),
  credit_days integer CHECK (credit_days IS NULL OR credit_days BETWEEN 0 AND 365),
  reason text NOT NULL CHECK (length(btrim(reason)) BETWEEN 1 AND 512),
  evidence_reference text NOT NULL CHECK (length(btrim(evidence_reference)) BETWEEN 1 AND 256),
  set_by uuid NOT NULL REFERENCES auth.users(id),
  set_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  request_key text NOT NULL CHECK (request_key ~ '^[A-Za-z0-9._-]{16,128}$'),
  PRIMARY KEY (final_invoice_id, version),
  UNIQUE (company_id, request_key),
  CHECK ((basis = 'credit_days') = (credit_days IS NOT NULL))
);
ALTER TABLE public.final_invoice_due_dates ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.final_invoice_due_dates FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER final_invoice_due_dates_immutable BEFORE UPDATE OR DELETE ON public.final_invoice_due_dates
  FOR EACH ROW EXECUTE FUNCTION public.prevent_finance_receipt_rewrite_v1();

-- A Finance exception that lets one reservation proceed despite overdue or unconfirmed receivables.
CREATE TABLE public.credit_policy_exceptions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id),
  final_invoice_id uuid NOT NULL REFERENCES public.final_invoices(id),
  kind text NOT NULL CHECK (kind = 'overdue_override'),
  reason text NOT NULL CHECK (length(btrim(reason)) BETWEEN 10 AND 512),
  evidence_reference text NOT NULL CHECK (length(btrim(evidence_reference)) BETWEEN 1 AND 256),
  granted_by uuid NOT NULL REFERENCES auth.users(id),
  granted_role text NOT NULL,
  granted_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  facts_snapshot jsonb NOT NULL
);
ALTER TABLE public.credit_policy_exceptions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.credit_policy_exceptions FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER credit_policy_exceptions_immutable BEFORE UPDATE OR DELETE ON public.credit_policy_exceptions
  FOR EACH ROW EXECUTE FUNCTION public.prevent_finance_receipt_rewrite_v1();

CREATE TABLE public.credit_exposure_reservations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id),
  final_invoice_id uuid NOT NULL REFERENCES public.final_invoices(id),
  order_id uuid NOT NULL REFERENCES public.orders(id),
  amount_minor bigint NOT NULL CHECK (amount_minor > 0),
  state text NOT NULL DEFAULT 'active' CHECK (state IN ('active','converted','released')),
  exception_id uuid REFERENCES public.credit_policy_exceptions(id),
  evidence_reference text NOT NULL CHECK (length(btrim(evidence_reference)) BETWEEN 1 AND 256),
  request_key text NOT NULL CHECK (request_key ~ '^[A-Za-z0-9._-]{16,128}$'),
  reserved_by uuid NOT NULL REFERENCES auth.users(id),
  reserved_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  -- The approved credit this reservation rests on can lapse. NULL means the underlying approval never expires.
  expires_at timestamptz,
  closed_by uuid REFERENCES auth.users(id),
  closed_at timestamptz,
  close_reason text,
  UNIQUE (company_id, request_key),
  CHECK ((state = 'active') = (closed_at IS NULL))
);
CREATE UNIQUE INDEX credit_exposure_reservations_one_active_uidx ON public.credit_exposure_reservations (final_invoice_id) WHERE state = 'active';
CREATE INDEX credit_exposure_reservations_company_idx ON public.credit_exposure_reservations (company_id, state);
ALTER TABLE public.credit_exposure_reservations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.credit_exposure_reservations FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.guard_credit_exposure_reservation_v1()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, public
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN RAISE EXCEPTION 'CREDIT_RESERVATION_DELETE_DENIED' USING ERRCODE = '55000'; END IF;
  IF NEW.id IS DISTINCT FROM OLD.id OR NEW.company_id IS DISTINCT FROM OLD.company_id OR NEW.final_invoice_id IS DISTINCT FROM OLD.final_invoice_id
     OR NEW.order_id IS DISTINCT FROM OLD.order_id OR NEW.amount_minor IS DISTINCT FROM OLD.amount_minor
     OR NEW.exception_id IS DISTINCT FROM OLD.exception_id OR NEW.request_key IS DISTINCT FROM OLD.request_key
     OR NEW.reserved_by IS DISTINCT FROM OLD.reserved_by OR NEW.reserved_at IS DISTINCT FROM OLD.reserved_at
     OR NEW.expires_at IS DISTINCT FROM OLD.expires_at THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_IDENTITY_IMMUTABLE' USING ERRCODE = '55000';
  END IF;
  IF NOT (OLD.state = 'active' AND NEW.state IN ('converted','released')) THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_TRANSITION_DENIED' USING ERRCODE = '55000';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.guard_credit_exposure_reservation_v1() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER credit_exposure_reservations_guard BEFORE UPDATE OR DELETE ON public.credit_exposure_reservations
  FOR EACH ROW EXECUTE FUNCTION public.guard_credit_exposure_reservation_v1();

-- What an issued invoice still owes in paise, from verified cash (net of reversals and variance already moved to
-- wallet) and applied wallet only. Approved credit is deliberately NOT subtracted: credit is not repayment.
CREATE FUNCTION public.final_invoice_unpaid_receivable_minor_v1(p_final_invoice_id uuid)
RETURNS bigint LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public
AS $$
DECLARE v_fi public.final_invoices%ROWTYPE; v_cash numeric; v_reversed numeric; v_moved numeric; v_wallet numeric;
BEGIN
  SELECT * INTO v_fi FROM public.final_invoices WHERE id = p_final_invoice_id AND status = 'ISSUED';
  IF NOT FOUND THEN RAISE EXCEPTION 'FINAL_INVOICE_NOT_FOUND' USING ERRCODE = 'P0001'; END IF;
  SELECT coalesce(sum(p.verified_amount), 0) INTO v_cash FROM public.order_payments p
   WHERE p.company_id = v_fi.company_id AND p.order_id = v_fi.order_id AND p.proforma_invoice_id = v_fi.proforma_invoice_id
     AND p.commercial_version_id = v_fi.commercial_version_id AND p.currency = v_fi.currency
     AND p.status = 'verified' AND coalesce(p.reversal_status, 'none') = 'none';
  SELECT coalesce(sum(l.amount_minor), 0)::numeric / 100 INTO v_reversed FROM public.finance_receipt_reversal_lines l
   WHERE l.proforma_invoice_id = v_fi.proforma_invoice_id;
  SELECT coalesce(sum(vc.amount_minor), 0)::numeric / 100 INTO v_moved FROM public.final_invoice_variance_credits vc
   WHERE vc.proforma_invoice_id = v_fi.proforma_invoice_id;
  SELECT coalesce(sum(w.amount), 0) INTO v_wallet FROM public.wallet_transactions w
   WHERE w.company_id = v_fi.company_id AND w.order_id = v_fi.order_id AND w.proforma_invoice_id = v_fi.proforma_invoice_id
     AND w.commercial_version_id = v_fi.commercial_version_id AND w.currency = v_fi.currency AND w.direction = 'debit'
     AND NOT EXISTS (SELECT 1 FROM public.wallet_transactions rr WHERE rr.reversal_of_id = w.id);
  RETURN greatest(0, round((v_fi.gross_total - public.invoice_cash_coverage_net_v1(v_cash, v_reversed, v_moved)
    - public.invoice_wallet_coverage_net_v1(v_cash, v_reversed, v_moved, v_wallet)) * 100))::bigint;
END;
$$;
REVOKE ALL ON FUNCTION public.final_invoice_unpaid_receivable_minor_v1(uuid) FROM PUBLIC, anon, authenticated, service_role;

-- An order's receivable counts as utilized exposure once it has physically dispatched (durable dispatch proof, which a
-- later change of clearance cannot undo) or while its latest dispatch clearance is GRANTED (a clearance commitment
-- before release, which returns capacity when revoked unused).
CREATE FUNCTION public.credit_invoice_counts_as_utilized_v1(p_order_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public
AS $$
  SELECT EXISTS (SELECT 1 FROM public.dispatch_proof_packets d WHERE d.order_id = p_order_id)
      OR EXISTS (
        SELECT 1 FROM public.finance_clearance_events e
         WHERE e.order_id = p_order_id AND e.clearance_type = 'DISPATCH' AND e.decision = 'GRANTED'
           AND NOT EXISTS (SELECT 1 FROM public.finance_clearance_events e2
                            WHERE e2.order_id = e.order_id AND e2.clearance_type = 'DISPATCH'
                              AND (e2.created_at, e2.id) > (e.created_at, e.id)));
$$;
REVOKE ALL ON FUNCTION public.credit_invoice_counts_as_utilized_v1(uuid) FROM PUBLIC, anon, authenticated, service_role;

-- Company-level facts. Internal: callers hold the company lock when they act on it.
CREATE FUNCTION public.credit_exposure_company_v1(p_company_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public
AS $$
DECLARE
  v_limit bigint; v_unpaid_dispatched bigint := 0; v_reserved bigint := 0; v_overdue integer := 0; v_unconfirmed integer := 0;
  v_today date := (statement_timestamp() AT TIME ZONE 'Asia/Kolkata')::date; v_due date; v_unpaid bigint; r record;
BEGIN
  SELECT coalesce(round(sum(cr.requested_amount) * 100), 0)::bigint INTO v_limit FROM public.credit_requests cr
   WHERE cr.company_id = p_company_id AND cr.credit_type = 'long_term_limit' AND cr.status = 'approved'
     AND (cr.expires_at IS NULL OR cr.expires_at > statement_timestamp());
  FOR r IN SELECT fi.id, fi.order_id FROM public.final_invoices fi WHERE fi.company_id = p_company_id AND fi.status = 'ISSUED'
  LOOP
    -- Exposure that has left the building or is committed by a live clearance; see credit_invoice_counts_as_utilized_v1.
    CONTINUE WHEN NOT public.credit_invoice_counts_as_utilized_v1(r.order_id);
    v_unpaid := public.final_invoice_unpaid_receivable_minor_v1(r.id);
    CONTINUE WHEN v_unpaid <= 0;
    v_unpaid_dispatched := v_unpaid_dispatched + v_unpaid;
    SELECT d.due_date INTO v_due FROM public.final_invoice_due_dates d WHERE d.final_invoice_id = r.id ORDER BY d.version DESC LIMIT 1;
    IF v_due IS NULL THEN v_unconfirmed := v_unconfirmed + 1; ELSIF v_due < v_today THEN v_overdue := v_overdue + 1; END IF;
  END LOOP;
  FOR r IN SELECT x.final_invoice_id, x.amount_minor FROM public.credit_exposure_reservations x
            WHERE x.company_id = p_company_id AND x.state = 'active'
              AND (x.expires_at IS NULL OR x.expires_at > statement_timestamp())
  LOOP
    v_reserved := v_reserved + least(r.amount_minor, public.final_invoice_unpaid_receivable_minor_v1(r.final_invoice_id));
  END LOOP;
  RETURN jsonb_build_object('company_id', p_company_id, 'sanctioned_limit_minor', v_limit,
    'unpaid_dispatched_credit_minor', v_unpaid_dispatched, 'active_reserved_minor', v_reserved,
    'headroom_minor', v_limit - v_unpaid_dispatched - v_reserved,
    'company_overdue_count', v_overdue, 'company_unconfirmed_due_dates', v_unconfirmed);
END;
$$;
REVOKE ALL ON FUNCTION public.credit_exposure_company_v1(uuid) FROM PUBLIC, anon, authenticated, service_role;

-- Invoice-level facts for settlement. Cheap while the rollout is disabled: company aggregates are added only when on.
CREATE FUNCTION public.credit_exposure_for_invoice_v1(p_final_invoice_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public
AS $$
DECLARE
  v_fi public.final_invoices%ROWTYPE; v_enabled boolean; v_unpaid bigint; v_credit bigint; v_due date; v_res public.credit_exposure_reservations%ROWTYPE;
  v_credit_expires timestamptz;
BEGIN
  SELECT * INTO v_fi FROM public.final_invoices WHERE id = p_final_invoice_id AND status = 'ISSUED';
  IF NOT FOUND THEN RAISE EXCEPTION 'FINAL_INVOICE_NOT_FOUND' USING ERRCODE = 'P0001'; END IF;
  v_enabled := coalesce((SELECT enabled FROM public.finance_credit_exposure_rollout WHERE singleton), false);
  v_unpaid := public.final_invoice_unpaid_receivable_minor_v1(p_final_invoice_id);
  SELECT CASE WHEN v_fi.currency = 'INR' THEN coalesce(round(sum(cr.requested_amount) * 100), 0)::bigint ELSE 0 END INTO v_credit
    FROM public.credit_requests cr
   WHERE cr.company_id = v_fi.company_id AND cr.order_id = v_fi.order_id AND cr.proforma_invoice_id = v_fi.proforma_invoice_id
     AND cr.commercial_version_id = v_fi.commercial_version_id AND cr.status = 'approved'
     AND (cr.expires_at IS NULL OR cr.expires_at > statement_timestamp());
  -- The reservation lapses with the earliest approval it rests on; it never lapses if any approval has no expiry.
  SELECT CASE WHEN count(*) FILTER (WHERE cr.expires_at IS NULL) > 0 THEN NULL ELSE min(cr.expires_at) END INTO v_credit_expires
    FROM public.credit_requests cr
   WHERE cr.company_id = v_fi.company_id AND cr.order_id = v_fi.order_id AND cr.proforma_invoice_id = v_fi.proforma_invoice_id
     AND cr.commercial_version_id = v_fi.commercial_version_id AND cr.status = 'approved'
     AND (cr.expires_at IS NULL OR cr.expires_at > statement_timestamp());
  SELECT d.due_date INTO v_due FROM public.final_invoice_due_dates d WHERE d.final_invoice_id = p_final_invoice_id ORDER BY d.version DESC LIMIT 1;
  SELECT * INTO v_res FROM public.credit_exposure_reservations WHERE final_invoice_id = p_final_invoice_id AND state = 'active'
     AND (expires_at IS NULL OR expires_at > statement_timestamp());
  RETURN jsonb_build_object('credit_gate_enabled', v_enabled, 'credit_is_repayment', false,
    'unpaid_receivable_minor', v_unpaid, 'approved_credit_minor', v_credit, 'credit_covered_minor', least(v_unpaid, v_credit),
    'credit_expires_at', v_credit_expires, 'invoice_counts_as_utilized', public.credit_invoice_counts_as_utilized_v1(v_fi.order_id),
    'due_date', v_due, 'due_date_confirmed', v_due IS NOT NULL,
    'active_reservation_minor', coalesce(v_res.amount_minor, 0), 'active_reservation_exception', v_res.exception_id IS NOT NULL)
    || CASE WHEN v_enabled THEN public.credit_exposure_company_v1(v_fi.company_id) ELSE '{}'::jsonb END;
END;
$$;
REVOKE ALL ON FUNCTION public.credit_exposure_for_invoice_v1(uuid) FROM PUBLIC, anon, authenticated, service_role;

-- Finance sets the authoritative due date: invoice_date plus sanctioned credit days, or an explicit commercial date.
CREATE FUNCTION public.set_final_invoice_due_date_v1(
  p_final_invoice_id uuid, p_due_date date, p_basis text, p_credit_days integer,
  p_reason text, p_evidence_reference text, p_idempotency_key text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_actor uuid := auth.uid(); v_role text; v_fi public.final_invoices%ROWTYPE; v_prior public.final_invoice_due_dates%ROWTYPE; v_version integer;
  v_latest public.final_invoice_due_dates%ROWTYPE;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'FINAL_INVOICE_DUE_DATE_APPROVER_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_final_invoice_id IS NULL OR p_due_date IS NULL OR p_basis IS NULL OR p_basis NOT IN ('credit_days','commercial_version')
     OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 512
     OR p_evidence_reference IS NULL OR length(btrim(p_evidence_reference)) NOT BETWEEN 1 AND 256
     OR p_idempotency_key IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9._-]{16,128}$'
     OR (p_basis = 'credit_days' AND (p_credit_days IS NULL OR p_credit_days NOT BETWEEN 0 AND 365))
     OR (p_basis = 'commercial_version' AND p_credit_days IS NOT NULL) THEN
    RAISE EXCEPTION 'FINAL_INVOICE_DUE_DATE_EVIDENCE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_fi FROM public.final_invoices WHERE id = p_final_invoice_id AND status = 'ISSUED';
  IF NOT FOUND THEN RAISE EXCEPTION 'FINAL_INVOICE_NOT_FOUND' USING ERRCODE = 'P0001'; END IF;
  IF (p_basis = 'credit_days' AND p_due_date <> v_fi.invoice_date + p_credit_days)
     OR (p_basis = 'commercial_version' AND (p_due_date < v_fi.invoice_date OR p_due_date > v_fi.invoice_date + 365)) THEN
    RAISE EXCEPTION 'FINAL_INVOICE_DUE_DATE_INVALID' USING ERRCODE = '22023';
  END IF;
  PERFORM public.lock_finance_dispatch_eligibility_company_v1(v_fi.company_id);
  SELECT * INTO v_prior FROM public.final_invoice_due_dates WHERE company_id = v_fi.company_id AND request_key = p_idempotency_key;
  IF FOUND THEN
    IF v_prior.final_invoice_id IS DISTINCT FROM p_final_invoice_id OR v_prior.due_date IS DISTINCT FROM p_due_date
       OR v_prior.basis IS DISTINCT FROM p_basis OR v_prior.credit_days IS DISTINCT FROM p_credit_days OR v_prior.set_by IS DISTINCT FROM v_actor THEN
      RAISE EXCEPTION 'FINAL_INVOICE_DUE_DATE_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN jsonb_build_object('final_invoice_id', p_final_invoice_id, 'version', v_prior.version, 'due_date', v_prior.due_date, 'already_applied', true);
  END IF;
  -- Moving a due date later can take an overdue invoice out of the credit block, so only an approver other than the one
  -- who set the date it replaces may extend it. NOTE: no sanctioned credit-term source exists in the schema yet, so
  -- the first version cannot be bound to a sanctioned term here; that binding is an activation prerequisite.
  SELECT * INTO v_latest FROM public.final_invoice_due_dates WHERE final_invoice_id = p_final_invoice_id ORDER BY version DESC LIMIT 1;
  IF FOUND AND p_due_date > v_latest.due_date AND v_latest.set_by = v_actor THEN
    RAISE EXCEPTION 'FINAL_INVOICE_DUE_DATE_EXTENSION_INDEPENDENT_APPROVER_REQUIRED' USING ERRCODE = '42501';
  END IF;
  SELECT coalesce(max(version), 0) + 1 INTO v_version FROM public.final_invoice_due_dates WHERE final_invoice_id = p_final_invoice_id;
  INSERT INTO public.final_invoice_due_dates(final_invoice_id, version, company_id, due_date, basis, credit_days, reason, evidence_reference, set_by, request_key)
  VALUES (p_final_invoice_id, v_version, v_fi.company_id, p_due_date, p_basis, p_credit_days, btrim(p_reason), btrim(p_evidence_reference), v_actor, p_idempotency_key);
  RETURN jsonb_build_object('final_invoice_id', p_final_invoice_id, 'version', v_version, 'due_date', p_due_date, 'already_applied', false);
END;
$$;
REVOKE ALL ON FUNCTION public.set_final_invoice_due_date_v1(uuid,date,text,integer,text,text,text) FROM PUBLIC, anon, authenticated, service_role;

-- Atomic reservation of revolving credit exposure for the part of an invoice that approved credit carries to dispatch.
-- Takes the same company lock as dispatch clearance, so two reservations or a reservation and a clearance serialise.
-- The limit is never bypassable; overdue or unconfirmed-due-date receivables block unless a governed exception is given.
CREATE FUNCTION public.reserve_credit_exposure_v1(
  p_final_invoice_id uuid, p_evidence_reference text, p_idempotency_key text, p_overdue_exception_reason text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_actor uuid := auth.uid(); v_role text; v_fi public.final_invoices%ROWTYPE; v_prior public.credit_exposure_reservations%ROWTYPE;
  v_exposure jsonb; v_covered bigint; v_blocking integer; v_exception uuid; v_id uuid; v_reason text := nullif(btrim(p_overdue_exception_reason), '');
  v_expires timestamptz;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_APPROVER_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_final_invoice_id IS NULL OR p_evidence_reference IS NULL OR length(btrim(p_evidence_reference)) NOT BETWEEN 1 AND 256
     OR p_idempotency_key IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9._-]{16,128}$'
     OR (v_reason IS NOT NULL AND length(v_reason) NOT BETWEEN 10 AND 512) THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_EVIDENCE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_fi FROM public.final_invoices WHERE id = p_final_invoice_id AND status = 'ISSUED';
  IF NOT FOUND THEN RAISE EXCEPTION 'FINAL_INVOICE_NOT_FOUND' USING ERRCODE = 'P0001'; END IF;
  PERFORM public.lock_finance_dispatch_eligibility_v1(v_fi.order_id);
  PERFORM public.lock_finance_dispatch_eligibility_company_v1(v_fi.company_id);
  SELECT * INTO v_prior FROM public.credit_exposure_reservations WHERE company_id = v_fi.company_id AND request_key = p_idempotency_key;
  IF FOUND THEN
    IF v_prior.final_invoice_id IS DISTINCT FROM p_final_invoice_id OR v_prior.reserved_by IS DISTINCT FROM v_actor THEN
      RAISE EXCEPTION 'CREDIT_RESERVATION_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN jsonb_build_object('reservation_id', v_prior.id, 'amount_minor', v_prior.amount_minor, 'state', v_prior.state, 'already_applied', true);
  END IF;
  -- A reservation whose approval has lapsed cannot fund clearance, so it is closed (audit row kept) before it can block
  -- this or any other reservation for the company.
  UPDATE public.credit_exposure_reservations
     SET state = 'released', closed_by = v_actor, closed_at = statement_timestamp(),
         close_reason = 'Expired with the credit approval it was reserved against'
   WHERE company_id = v_fi.company_id AND state = 'active' AND expires_at IS NOT NULL AND expires_at <= statement_timestamp();
  IF EXISTS (SELECT 1 FROM public.credit_exposure_reservations WHERE final_invoice_id = p_final_invoice_id AND state = 'active') THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_ALREADY_ACTIVE' USING ERRCODE = '55000';
  END IF;
  v_exposure := public.credit_exposure_company_v1(v_fi.company_id) || public.credit_exposure_for_invoice_v1(p_final_invoice_id);
  v_expires := nullif(v_exposure ->> 'credit_expires_at', '')::timestamptz;
  v_covered := (v_exposure ->> 'credit_covered_minor')::bigint;
  IF v_covered <= 0 THEN RAISE EXCEPTION 'CREDIT_RESERVATION_NOT_REQUIRED' USING ERRCODE = '55000'; END IF;
  -- An invoice already counted as utilized (dispatched, or under a live clearance) is charged through its receivable;
  -- reserving it as well would charge the same credit twice.
  IF public.credit_invoice_counts_as_utilized_v1(v_fi.order_id) THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_INVOICE_ALREADY_UTILIZED' USING ERRCODE = '55000';
  END IF;
  IF (v_exposure ->> 'sanctioned_limit_minor')::bigint <= 0 THEN RAISE EXCEPTION 'CREDIT_NOT_SANCTIONED' USING ERRCODE = '55000'; END IF;
  IF (v_exposure ->> 'headroom_minor')::bigint < v_covered THEN RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED' USING ERRCODE = '55000'; END IF;
  v_blocking := (v_exposure ->> 'company_overdue_count')::integer + (v_exposure ->> 'company_unconfirmed_due_dates')::integer;
  IF v_blocking > 0 THEN
    IF v_reason IS NULL THEN RAISE EXCEPTION 'CREDIT_OVERDUE_BLOCK' USING ERRCODE = '55000'; END IF;
    INSERT INTO public.credit_policy_exceptions(company_id, final_invoice_id, kind, reason, evidence_reference, granted_by, granted_role, facts_snapshot)
    VALUES (v_fi.company_id, p_final_invoice_id, 'overdue_override', v_reason, btrim(p_evidence_reference), v_actor, v_role, v_exposure)
    RETURNING id INTO v_exception;
  END IF;
  INSERT INTO public.credit_exposure_reservations(company_id, final_invoice_id, order_id, amount_minor, exception_id, evidence_reference, request_key, reserved_by, expires_at)
  VALUES (v_fi.company_id, p_final_invoice_id, v_fi.order_id, v_covered, v_exception, btrim(p_evidence_reference), p_idempotency_key, v_actor, v_expires)
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('reservation_id', v_id, 'amount_minor', v_covered, 'state', 'active', 'exception_id', v_exception,
    'expires_at', v_expires, 'already_applied', false);
END;
$$;
REVOKE ALL ON FUNCTION public.reserve_credit_exposure_v1(uuid,text,text,text) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.release_credit_exposure_v1(p_reservation_id uuid, p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_actor uuid := auth.uid(); v_role text; v_res public.credit_exposure_reservations%ROWTYPE;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_APPROVER_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_reservation_id IS NULL OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 512 THEN
    RAISE EXCEPTION 'CREDIT_RESERVATION_EVIDENCE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_res FROM public.credit_exposure_reservations WHERE id = p_reservation_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'CREDIT_RESERVATION_NOT_FOUND' USING ERRCODE = 'P0002'; END IF;
  PERFORM public.lock_finance_dispatch_eligibility_company_v1(v_res.company_id);
  SELECT * INTO v_res FROM public.credit_exposure_reservations WHERE id = p_reservation_id FOR UPDATE;
  IF v_res.state = 'released' AND v_res.closed_by = v_actor AND v_res.close_reason = btrim(p_reason) THEN
    RETURN jsonb_build_object('reservation_id', p_reservation_id, 'state', 'released', 'already_applied', true);
  END IF;
  IF v_res.state <> 'active' THEN RAISE EXCEPTION 'CREDIT_RESERVATION_TRANSITION_DENIED' USING ERRCODE = '55000'; END IF;
  UPDATE public.credit_exposure_reservations SET state = 'released', closed_by = v_actor, closed_at = statement_timestamp(), close_reason = btrim(p_reason)
   WHERE id = p_reservation_id;
  RETURN jsonb_build_object('reservation_id', p_reservation_id, 'state', 'released', 'already_applied', false);
END;
$$;
REVOKE ALL ON FUNCTION public.release_credit_exposure_v1(uuid,text) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.list_credit_exposure_v1(p_company_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_actor uuid := auth.uid(); v_role text;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','FINANCE_EXEC','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'CREDIT_EXPOSURE_FINANCE_REQUIRED' USING ERRCODE = '42501';
  END IF;
  RETURN jsonb_build_object('gate_enabled', coalesce((SELECT enabled FROM public.finance_credit_exposure_rollout WHERE singleton), false),
    'credit_is_repayment', false, 'exposure', public.credit_exposure_company_v1(p_company_id),
    'reservations', coalesce((SELECT jsonb_agg(jsonb_build_object('reservation_id', x.id, 'final_invoice_id', x.final_invoice_id,
        'amount_minor', x.amount_minor, 'state', x.state, 'has_exception', x.exception_id IS NOT NULL, 'reserved_at', x.reserved_at,
        'expires_at', x.expires_at)
        ORDER BY x.reserved_at DESC, x.id) FROM (SELECT * FROM public.credit_exposure_reservations WHERE company_id = p_company_id
        ORDER BY reserved_at DESC, id LIMIT 50) x), '[]'::jsonb));
END;
$$;
REVOKE ALL ON FUNCTION public.list_credit_exposure_v1(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.list_credit_exposure_v1(uuid) TO authenticated;

-- Settlement facts now carry the credit exposure facts. All previous keys are unchanged.
CREATE OR REPLACE FUNCTION public.get_final_settlement_facts_v1(p_final_invoice_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path=pg_catalog,public,auth
AS $$
DECLARE v_invoice public.final_invoices%rowtype; v_payment jsonb; v_verified numeric; v_wallet numeric; v_credit numeric; v_net numeric; v_excess numeric; v_exposure jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_internal_staff(auth.uid()) THEN RAISE EXCEPTION 'FINAL_SETTLEMENT_INTERNAL_ONLY' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_invoice FROM public.final_invoices WHERE id=p_final_invoice_id AND status='ISSUED';
  IF NOT FOUND THEN RAISE EXCEPTION 'FINAL_INVOICE_NOT_FOUND' USING ERRCODE='P0001'; END IF;
  v_payment:=public.get_order_payment_facts_v1(v_invoice.proforma_invoice_id);
  v_verified:=coalesce((v_payment->>'verified_total')::numeric,0);
  SELECT coalesce(sum(amount),0) INTO v_wallet FROM public.wallet_transactions
   WHERE order_id=v_invoice.order_id AND proforma_invoice_id=v_invoice.proforma_invoice_id
     AND commercial_version_id=v_invoice.commercial_version_id AND direction='debit';
  -- Variance already credited back to wallet that verified cash could not carry came out of applied wallet.
  v_wallet:=greatest(0,v_wallet-coalesce((v_payment->>'variance_moved_from_wallet')::numeric,0));
  SELECT coalesce(sum(requested_amount),0) INTO v_credit FROM public.credit_requests
   WHERE order_id=v_invoice.order_id AND proforma_invoice_id=v_invoice.proforma_invoice_id
     AND commercial_version_id=v_invoice.commercial_version_id AND status='approved'
     AND (expires_at IS NULL OR expires_at>statement_timestamp());
  v_net:=greatest(0,round(v_invoice.gross_total-v_verified-v_wallet-v_credit,2));
  v_excess:=greatest(0,round(v_verified+v_wallet+v_credit-v_invoice.gross_total,2));
  v_exposure:=public.credit_exposure_for_invoice_v1(v_invoice.id);
  RETURN jsonb_build_object('final_invoice_id',v_invoice.id,'order_id',v_invoice.order_id,'pi_id',v_invoice.proforma_invoice_id,
    'commercial_version_id',v_invoice.commercial_version_id,'invoice_gross_total',v_invoice.gross_total,
    'verified_payment_total',v_verified,'wallet_applied_total',v_wallet,'approved_credit_total',v_credit,
    'net_due',v_net,'excess_coverage',v_excess,'settled_for_dispatch',(v_net<=0.01),'payment_facts',v_payment,
    'credit_exposure',v_exposure,'facts_as_of',statement_timestamp(),'settlement_facts_only',true);
END;
$$;


-- Dispatch clearance: when the rollout is enabled and approved credit carries part of the balance, GRANTED needs an
-- active reservation covering it, no unexcepted overdue receivable and headroom; the reservation is then converted.
CREATE OR REPLACE FUNCTION public.decide_finance_dispatch_clearance_v1(
  p_final_invoice_id uuid,
  p_decision text,
  p_reason text,
  p_evidence_reference text,
  p_correlation_id text,
  p_idempotency_key text,
  p_actor_id uuid DEFAULT auth.uid()
) RETURNS TABLE(clearance_event_id uuid,decision text,already_decided boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public,auth,extensions
AS $$
DECLARE v_actor uuid:=coalesce(p_actor_id,auth.uid()); v_role text; v_decision text:=upper(btrim(coalesce(p_decision,'')));
  v_invoice public.final_invoices%rowtype; v_settlement jsonb; v_eway public.eway_bill_evidence%rowtype;
  v_latest public.finance_clearance_events%rowtype; v_existing public.finance_clearance_idempotency%rowtype;
  v_event public.finance_clearance_events%rowtype; v_operation text; v_fingerprint text; v_response jsonb;
  v_res public.credit_exposure_reservations%rowtype; v_exposure jsonb; v_credit_minor bigint;
BEGIN
  v_role:=public.assert_finance_clearance_actor_v1(v_actor);
  IF v_decision NOT IN('GRANTED','DENIED','REVOKED') OR length(btrim(coalesce(p_reason,'')))<5
     OR nullif(btrim(p_evidence_reference),'') IS NULL OR nullif(btrim(p_correlation_id),'') IS NULL OR nullif(btrim(p_idempotency_key),'') IS NULL THEN
    RAISE EXCEPTION 'FINANCE_DISPATCH_CLEARANCE_EVIDENCE_REQUIRED' USING ERRCODE='P0001';
  END IF;
  SELECT * INTO v_invoice FROM public.final_invoices WHERE id=p_final_invoice_id AND status='ISSUED';
  IF NOT FOUND THEN RAISE EXCEPTION 'FINAL_INVOICE_NOT_FOUND' USING ERRCODE='P0001'; END IF;
  PERFORM public.lock_finance_dispatch_eligibility_v1(v_invoice.order_id);
  PERFORM public.lock_finance_dispatch_eligibility_company_v1(v_invoice.company_id);
  PERFORM public.assert_active_operations_clearance_v1(v_invoice.order_id);
  v_settlement:=public.get_final_settlement_facts_v1(p_final_invoice_id);
  SELECT * INTO v_eway FROM public.eway_bill_evidence WHERE final_invoice_id=p_final_invoice_id ORDER BY created_at DESC LIMIT 1;

  SELECT * INTO v_latest FROM public.finance_clearance_events e
   WHERE e.order_id=v_invoice.order_id AND e.clearance_type='DISPATCH' ORDER BY e.created_at DESC,e.id DESC LIMIT 1;
  IF v_decision='GRANTED' THEN
    IF coalesce((v_settlement->>'settled_for_dispatch')::boolean,false) IS NOT TRUE THEN
      RAISE EXCEPTION 'FINANCE_DISPATCH_CLEARANCE_BALANCE_OUTSTANDING' USING ERRCODE='55000';
    END IF;
    IF v_eway.id IS NULL OR v_eway.status NOT IN('VALIDATED','NOT_REQUIRED')
       OR (v_eway.status='VALIDATED' AND v_eway.valid_until IS NOT NULL AND v_eway.valid_until<=statement_timestamp()) THEN
      RAISE EXCEPTION 'FINANCE_DISPATCH_CLEARANCE_EWAY_REQUIRED' USING ERRCODE='55000';
    END IF;
  END IF;
  IF v_decision='REVOKED' AND (v_latest.id IS NULL OR v_latest.decision<>'GRANTED') THEN
    RAISE EXCEPTION 'FINANCE_DISPATCH_CLEARANCE_NOT_ACTIVE' USING ERRCODE='55000';
  END IF;

  v_operation:=CASE v_decision WHEN 'GRANTED' THEN 'GRANT_DISPATCH' WHEN 'DENIED' THEN 'DENY_DISPATCH' ELSE 'REVOKE_DISPATCH' END;
  v_fingerprint:=encode(extensions.digest(jsonb_build_object('operation',v_operation,'final_invoice_id',p_final_invoice_id,
    'reason',btrim(p_reason),'evidence_reference',btrim(p_evidence_reference),'correlation_id',btrim(p_correlation_id),
    -- Canonical settlement for the fingerprint: the keys this change family added (credit exposure, variance and reversal
    -- netting inside payment facts) are excluded, so a retry of a decision stored before the upgrade still replays
    -- while a changed evidence, amount or payment still conflicts.
    'settlement',jsonb_set(v_settlement-'facts_as_of'-'credit_exposure','{payment_facts}',
      (v_settlement->'payment_facts')-'variance_moved_to_wallet'-'variance_moved_from_wallet'-'reversed_receipts'),
    'eway_evidence_id',v_eway.id)::text,'sha256'),'hex');
  SELECT * INTO v_existing FROM public.finance_clearance_idempotency WHERE idempotency_key=btrim(p_idempotency_key) FOR UPDATE;
  IF FOUND THEN
    IF v_existing.actor_id IS DISTINCT FROM v_actor OR v_existing.request_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION 'FINANCE_CLEARANCE_IDEMPOTENCY_CONFLICT' USING ERRCODE='23505';
    END IF;
    RETURN QUERY SELECT v_existing.clearance_event_id,(v_existing.response->>'decision')::text,true; RETURN;
  END IF;

  -- Any active reservation for this invoice is settled by a grant: converted when the grant uses credit, released when
  -- verified funds already cover dispatch (or the approval lapsed), so it cannot be counted again next to the receivable.
  IF v_decision='GRANTED' THEN
    v_exposure:=v_settlement->'credit_exposure';
    v_credit_minor:=coalesce((v_exposure->>'credit_covered_minor')::bigint,0);
    SELECT * INTO v_res FROM public.credit_exposure_reservations WHERE final_invoice_id=p_final_invoice_id AND state='active' FOR UPDATE;
  END IF;
  -- Revolving credit gate (rollout-controlled). Runs after the idempotent replay, so replays stay stable.
  IF v_decision='GRANTED' AND coalesce((SELECT r.enabled FROM public.finance_credit_exposure_rollout r WHERE r.singleton),false) THEN
    IF v_credit_minor>0 THEN
      IF v_res.id IS NULL OR v_res.amount_minor<v_credit_minor
         OR (v_res.expires_at IS NOT NULL AND v_res.expires_at<=statement_timestamp()) THEN
        RAISE EXCEPTION 'FINANCE_DISPATCH_CLEARANCE_CREDIT_RESERVATION_REQUIRED' USING ERRCODE='55000';
      END IF;
      IF coalesce((v_exposure->>'company_overdue_count')::integer,0)+coalesce((v_exposure->>'company_unconfirmed_due_dates')::integer,0)>0
         AND v_res.exception_id IS NULL THEN
        RAISE EXCEPTION 'FINANCE_DISPATCH_CLEARANCE_OVERDUE_BLOCK' USING ERRCODE='55000';
      END IF;
      IF coalesce((v_exposure->>'headroom_minor')::bigint,-1)<0 THEN
        RAISE EXCEPTION 'FINANCE_DISPATCH_CLEARANCE_CREDIT_LIMIT_EXCEEDED' USING ERRCODE='55000';
      END IF;
    END IF;
  END IF;

  INSERT INTO public.finance_clearance_events(order_id,company_id,proforma_invoice_id,commercial_version_id,clearance_type,decision,
    commercial_value,required_advance,verified_payment_amount,wallet_applied_amount,approved_credit_amount,covered_amount,
    reason,evidence_reference,actor_id,actor_role,source_channel,source_reference,correlation_id,idempotency_key,facts_snapshot)
  VALUES(v_invoice.order_id,v_invoice.company_id,v_invoice.proforma_invoice_id,v_invoice.commercial_version_id,'DISPATCH',v_decision,
    v_invoice.gross_total,0,(v_settlement->>'verified_payment_total')::numeric,(v_settlement->>'wallet_applied_total')::numeric,
    (v_settlement->>'approved_credit_total')::numeric,
    (v_settlement->>'verified_payment_total')::numeric+(v_settlement->>'wallet_applied_total')::numeric+(v_settlement->>'approved_credit_total')::numeric,
    btrim(p_reason),btrim(p_evidence_reference),v_actor,v_role,'FINANCE',p_final_invoice_id::text,btrim(p_correlation_id),btrim(p_idempotency_key),
    jsonb_build_object('final_invoice_id',p_final_invoice_id,'settlement',v_settlement,'eway_evidence_id',v_eway.id,'dispatch_release_mutated',false))
  RETURNING * INTO v_event;
  IF v_res.id IS NOT NULL THEN
    IF v_credit_minor>0 AND (v_res.expires_at IS NULL OR v_res.expires_at>statement_timestamp()) THEN
      UPDATE public.credit_exposure_reservations SET state='converted',closed_by=v_actor,closed_at=statement_timestamp(),close_reason='Converted by dispatch clearance' WHERE id=v_res.id;
    ELSE
      UPDATE public.credit_exposure_reservations SET state='released',closed_by=v_actor,closed_at=statement_timestamp(),
        close_reason='Released by dispatch clearance: verified funds cover dispatch or the credit approval lapsed' WHERE id=v_res.id;
    END IF;
  END IF;
  v_response:=jsonb_build_object('clearance_event_id',v_event.id,'decision',v_event.decision,'clearance_type','DISPATCH','order_id',v_invoice.order_id);
  INSERT INTO public.finance_clearance_idempotency(idempotency_key,operation,request_fingerprint,clearance_event_id,actor_id,response)
  VALUES(btrim(p_idempotency_key),v_operation,v_fingerprint,v_event.id,v_actor,v_response);
  RETURN QUERY SELECT v_event.id,v_event.decision,false;
END;
$$;


-- Repayment review keeps credit separate from cash and wallet. It now nets receipt reversals and variance already
-- moved to wallet, and reports the authoritative due date instead of an always-false confirmation flag.
CREATE OR REPLACE FUNCTION public.get_company_repayment_review_v1(p_company_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,public,auth
AS $$
DECLARE v_role text; v_rows jsonb; v_company public.companies%ROWTYPE;
BEGIN
 v_role:=public.assert_credit_actor_v1(auth.uid(),'SHORT_TERM');
 IF v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','FINANCE_EXEC','ADMIN','SUPER_ADMIN','OWNER') THEN
   RAISE EXCEPTION 'REPAYMENT_REVIEW_FINANCE_REQUIRED' USING ERRCODE='42501';
 END IF;
 SELECT * INTO v_company FROM public.companies WHERE id=p_company_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'REPAYMENT_REVIEW_COMPANY_NOT_FOUND' USING ERRCODE='P0002'; END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object(
   'invoice_id',q.id,'order_id',q.order_id,'invoice_number',q.invoice_number,'invoice_date',q.invoice_date,'currency',q.currency,
   'gross_minor',round(q.gross_total*100)::bigint,'cash_verified_minor',round(q.cash_verified*100)::bigint,
   'wallet_applied_minor',round(q.wallet_applied*100)::bigint,'approved_credit_minor',round(q.approved_credit*100)::bigint,
   'unpaid_before_adjustments_minor',round(greatest(0,q.gross_total-q.cash_verified-q.wallet_applied)*100)::bigint,
   'adjustment_count',q.adjustment_count,'ambiguous_invoice_binding',q.ambiguous_invoice_binding,
   'due_date_confirmed',EXISTS(SELECT 1 FROM public.final_invoice_due_dates d WHERE d.final_invoice_id=q.id),
   'due_date',(SELECT d.due_date FROM public.final_invoice_due_dates d WHERE d.final_invoice_id=q.id ORDER BY d.version DESC LIMIT 1)
 ) ORDER BY q.invoice_date,q.id),'[]'::jsonb) INTO v_rows
 FROM (
   SELECT x.*,
    public.invoice_cash_coverage_net_v1(x.cash_raw, x.reversed_amt, x.moved_amt) AS cash_verified,
    public.invoice_wallet_coverage_net_v1(x.cash_raw, x.reversed_amt, x.moved_amt, x.wallet_raw) AS wallet_applied
   FROM (
   SELECT fi.*,
    coalesce((SELECT sum(p.verified_amount) FROM public.order_payments p
      WHERE p.company_id=fi.company_id AND p.order_id=fi.order_id AND p.proforma_invoice_id=fi.proforma_invoice_id
        AND p.commercial_version_id=fi.commercial_version_id AND p.currency=fi.currency
        AND p.status='verified' AND coalesce(p.reversal_status,'none')='none'),0) AS cash_raw,
    coalesce((SELECT sum(l.amount_minor) FROM public.finance_receipt_reversal_lines l WHERE l.proforma_invoice_id=fi.proforma_invoice_id),0)::numeric/100 AS reversed_amt,
    coalesce((SELECT sum(vc.amount_minor) FROM public.final_invoice_variance_credits vc WHERE vc.proforma_invoice_id=fi.proforma_invoice_id),0)::numeric/100 AS moved_amt,
    coalesce((SELECT sum(w.amount) FROM public.wallet_transactions w
      WHERE w.company_id=fi.company_id AND w.order_id=fi.order_id AND w.proforma_invoice_id=fi.proforma_invoice_id
        AND w.commercial_version_id=fi.commercial_version_id AND w.currency=fi.currency AND w.direction='debit'
        AND NOT EXISTS(SELECT 1 FROM public.wallet_transactions rr WHERE rr.reversal_of_id=w.id)),0) AS wallet_raw,
    CASE WHEN fi.currency='INR' THEN coalesce((SELECT sum(cr.requested_amount) FROM public.credit_requests cr
      WHERE cr.company_id=fi.company_id AND cr.order_id=fi.order_id AND cr.proforma_invoice_id=fi.proforma_invoice_id
        AND cr.commercial_version_id=fi.commercial_version_id AND cr.status='approved'
        AND (cr.expires_at IS NULL OR cr.expires_at>statement_timestamp())),0) ELSE 0 END AS approved_credit,
    (SELECT count(*) FROM public.commercial_adjustments a WHERE a.final_invoice_id=fi.id) AS adjustment_count,
    EXISTS(SELECT 1 FROM public.final_invoices f2 WHERE f2.id<>fi.id AND f2.proforma_invoice_id=fi.proforma_invoice_id
      AND f2.status='ISSUED') AS ambiguous_invoice_binding
   FROM public.final_invoices fi WHERE fi.company_id=p_company_id AND fi.status='ISSUED'
   ORDER BY fi.invoice_date DESC,fi.id LIMIT 100
   ) x
 ) q;
 RETURN jsonb_build_object('contract','OA-FIN-PAY-002','company_id',p_company_id,
   'credit_is_repayment',false,'auto_credit_authorization_ready',false,'review_only',true,
   'credit_exposure_gate_enabled',coalesce((SELECT r.enabled FROM public.finance_credit_exposure_rollout r WHERE r.singleton),false),
   'truncated', (SELECT count(*)>100 FROM public.final_invoices fi WHERE fi.company_id=p_company_id AND fi.status='ISSUED'),
   'rows',v_rows,'facts_as_of',statement_timestamp());
END;
$$;

