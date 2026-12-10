-- OA-FIN-PAY-002 stage 2a: company-bound verified beneficiary authority and wallet withdrawal hardening.
-- Additive over 20261210183729. Wallet withdrawals can no longer name free-text payout details: a withdrawal must
-- reference a beneficiary that belongs to the same company and has been independently verified by Finance.
-- Full account numbers are never stored: the registry keeps holder, bank, IFSC, last four digits and a salted
-- fingerprint for duplicate detection; Finance pays from the verified private proof document.
-- Mutating RPCs stay ungranted (held) until activation review, matching the withdrawal RPCs they protect.
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

CREATE TABLE public.company_verified_beneficiaries (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id),
  account_holder_name text NOT NULL CHECK (length(btrim(account_holder_name)) BETWEEN 1 AND 160 AND account_holder_name = btrim(account_holder_name)),
  bank_name text NOT NULL CHECK (length(btrim(bank_name)) BETWEEN 1 AND 120 AND bank_name = btrim(bank_name)),
  ifsc text NOT NULL CHECK (ifsc ~ '^[A-Z]{4}0[A-Z0-9]{6}$'),
  account_last4 text NOT NULL CHECK (account_last4 ~ '^[0-9]{4}$'),
  account_fingerprint text NOT NULL CHECK (account_fingerprint ~ '^[0-9a-f]{64}$'),
  proof_reference text NOT NULL CHECK (length(btrim(proof_reference)) BETWEEN 1 AND 256),
  request_key text NOT NULL CHECK (request_key ~ '^[A-Za-z0-9._-]{16,128}$'),
  submitted_by uuid NOT NULL REFERENCES auth.users(id),
  submitted_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  state text NOT NULL DEFAULT 'pending' CHECK (state IN ('pending','verified','rejected','revoked')),
  decided_by uuid REFERENCES auth.users(id),
  decided_at timestamptz,
  decision_reason text CHECK (decision_reason IS NULL OR length(btrim(decision_reason)) BETWEEN 1 AND 512),
  decision_evidence_reference text CHECK (decision_evidence_reference IS NULL OR length(btrim(decision_evidence_reference)) BETWEEN 1 AND 256),
  UNIQUE (company_id, request_key),
  CHECK ((state = 'pending') = (decided_by IS NULL)),
  CHECK ((decided_by IS NULL) = (decided_at IS NULL)),
  CHECK ((decided_by IS NULL) = (decision_reason IS NULL)),
  CHECK ((decided_by IS NULL) = (decision_evidence_reference IS NULL)),
  CHECK (decided_by IS NULL OR decided_by <> submitted_by)
);
-- A live (pending or verified) account may be registered once per company; rejected or revoked ones may be resubmitted.
CREATE UNIQUE INDEX company_verified_beneficiaries_live_account_uidx
  ON public.company_verified_beneficiaries (company_id, account_fingerprint) WHERE state IN ('pending','verified');
CREATE INDEX company_verified_beneficiaries_company_idx ON public.company_verified_beneficiaries (company_id, submitted_at DESC, id);
ALTER TABLE public.company_verified_beneficiaries ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.company_verified_beneficiaries FROM PUBLIC, anon, authenticated, service_role;

CREATE TABLE public.company_beneficiary_events (
  beneficiary_id uuid NOT NULL REFERENCES public.company_verified_beneficiaries(id),
  event_key text NOT NULL CHECK (event_key ~ '^[A-Za-z0-9._-]{16,128}$'),
  action text NOT NULL CHECK (action IN ('submit','verify','reject','revoke')),
  state_after text NOT NULL CHECK (state_after IN ('pending','verified','rejected','revoked')),
  actor_id uuid NOT NULL REFERENCES auth.users(id),
  reason text NOT NULL CHECK (length(btrim(reason)) BETWEEN 1 AND 512),
  evidence_reference text NOT NULL CHECK (length(btrim(evidence_reference)) BETWEEN 1 AND 256),
  created_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  PRIMARY KEY (beneficiary_id, event_key)
);
ALTER TABLE public.company_beneficiary_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.company_beneficiary_events FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER company_beneficiary_event_immutable BEFORE UPDATE OR DELETE ON public.company_beneficiary_events
  FOR EACH ROW EXECUTE FUNCTION public.prevent_company_commercial_policy_rewrite_v1();

-- Identity facts never change; state moves only pending -> verified|rejected and verified -> revoked. No deletes.
CREATE FUNCTION public.guard_company_beneficiary_update_v1()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, public
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'COMPANY_BENEFICIARY_DELETE_DENIED' USING ERRCODE = '55000';
  END IF;
  IF NEW.id IS DISTINCT FROM OLD.id OR NEW.company_id IS DISTINCT FROM OLD.company_id
     OR NEW.account_holder_name IS DISTINCT FROM OLD.account_holder_name OR NEW.bank_name IS DISTINCT FROM OLD.bank_name
     OR NEW.ifsc IS DISTINCT FROM OLD.ifsc OR NEW.account_last4 IS DISTINCT FROM OLD.account_last4
     OR NEW.account_fingerprint IS DISTINCT FROM OLD.account_fingerprint OR NEW.proof_reference IS DISTINCT FROM OLD.proof_reference
     OR NEW.request_key IS DISTINCT FROM OLD.request_key OR NEW.submitted_by IS DISTINCT FROM OLD.submitted_by
     OR NEW.submitted_at IS DISTINCT FROM OLD.submitted_at THEN
    RAISE EXCEPTION 'COMPANY_BENEFICIARY_IDENTITY_IMMUTABLE' USING ERRCODE = '55000';
  END IF;
  IF NOT ((OLD.state = 'pending' AND NEW.state IN ('verified','rejected')) OR (OLD.state = 'verified' AND NEW.state = 'revoked')) THEN
    RAISE EXCEPTION 'COMPANY_BENEFICIARY_TRANSITION_DENIED' USING ERRCODE = '55000';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.guard_company_beneficiary_update_v1() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER company_beneficiary_guard BEFORE UPDATE OR DELETE ON public.company_verified_beneficiaries
  FOR EACH ROW EXECUTE FUNCTION public.guard_company_beneficiary_update_v1();

-- A buyer of the company submits a beneficiary with private proof. Submission is evidence only, never verification.
CREATE FUNCTION public.submit_company_beneficiary_v1(
  p_account_holder_name text, p_bank_name text, p_ifsc text, p_account_number text,
  p_proof_reference text, p_idempotency_key text
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_actor uuid := auth.uid(); v_company uuid; v_row public.company_verified_beneficiaries%ROWTYPE;
  v_holder text := btrim(p_account_holder_name); v_bank text := btrim(p_bank_name); v_ifsc text := upper(btrim(p_ifsc));
  v_account text := btrim(p_account_number); v_proof text := btrim(p_proof_reference); v_fingerprint text;
BEGIN
  IF v_actor IS NULL THEN RAISE EXCEPTION 'COMPANY_BENEFICIARY_AUTH_REQUIRED' USING ERRCODE = '42501'; END IF;
  v_company := public.customer_buyer_eligible_company_id();
  IF v_company IS NULL THEN RAISE EXCEPTION 'COMPANY_BENEFICIARY_COMPANY_REQUIRED' USING ERRCODE = '42501'; END IF;
  IF v_holder IS NULL OR length(v_holder) NOT BETWEEN 1 AND 160 OR v_bank IS NULL OR length(v_bank) NOT BETWEEN 1 AND 120
     OR v_ifsc IS NULL OR v_ifsc !~ '^[A-Z]{4}0[A-Z0-9]{6}$' OR v_account IS NULL OR v_account !~ '^[0-9]{9,18}$'
     OR v_proof IS NULL OR length(v_proof) NOT BETWEEN 1 AND 256
     OR p_idempotency_key IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9._-]{16,128}$' THEN
    RAISE EXCEPTION 'COMPANY_BENEFICIARY_EVIDENCE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  v_fingerprint := encode(sha256(convert_to(v_company::text || ':' || v_ifsc || ':' || v_account, 'UTF8')), 'hex');
  PERFORM pg_advisory_xact_lock(hashtextextended('beneficiary-company:' || v_company::text, 0));
  SELECT * INTO v_row FROM public.company_verified_beneficiaries WHERE company_id = v_company AND request_key = p_idempotency_key;
  IF FOUND THEN
    IF v_row.submitted_by IS DISTINCT FROM v_actor OR v_row.account_fingerprint IS DISTINCT FROM v_fingerprint
       OR v_row.account_holder_name IS DISTINCT FROM v_holder OR v_row.bank_name IS DISTINCT FROM v_bank
       OR v_row.ifsc IS DISTINCT FROM v_ifsc OR v_row.proof_reference IS DISTINCT FROM v_proof THEN
      RAISE EXCEPTION 'COMPANY_BENEFICIARY_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN v_row.id;
  END IF;
  IF EXISTS (SELECT 1 FROM public.company_verified_beneficiaries
              WHERE company_id = v_company AND account_fingerprint = v_fingerprint AND state IN ('pending','verified')) THEN
    RAISE EXCEPTION 'COMPANY_BENEFICIARY_ALREADY_REGISTERED' USING ERRCODE = '23505';
  END IF;
  INSERT INTO public.company_verified_beneficiaries(company_id, account_holder_name, bank_name, ifsc, account_last4,
    account_fingerprint, proof_reference, request_key, submitted_by)
  VALUES (v_company, v_holder, v_bank, v_ifsc, right(v_account, 4), v_fingerprint, v_proof, p_idempotency_key, v_actor)
  RETURNING * INTO v_row;
  INSERT INTO public.company_beneficiary_events(beneficiary_id, event_key, action, state_after, actor_id, reason, evidence_reference)
  VALUES (v_row.id, p_idempotency_key, 'submit', 'pending', v_actor, 'Beneficiary submitted for verification', v_proof);
  RETURN v_row.id;
END;
$$;
REVOKE ALL ON FUNCTION public.submit_company_beneficiary_v1(text,text,text,text,text,text) FROM PUBLIC, anon, authenticated, service_role;
-- Held: not granted until activation review, like the withdrawal RPCs.

-- Finance verifies, rejects or revokes. AAL2 and a Finance/management role come from assert_credit_actor_v1; the
-- decider must differ from the submitter. A beneficiary tied to an open withdrawal cannot be revoked.
CREATE FUNCTION public.decide_company_beneficiary_v1(
  p_beneficiary_id uuid, p_action text, p_reason text, p_evidence_reference text, p_event_key text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_actor uuid := auth.uid(); v_role text; v_company uuid; v_row public.company_verified_beneficiaries%ROWTYPE;
  v_prior public.company_beneficiary_events%ROWTYPE; v_next text;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'COMPANY_BENEFICIARY_APPROVER_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_action IS NULL OR p_action NOT IN ('verify','reject','revoke')
     OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 512
     OR p_evidence_reference IS NULL OR length(btrim(p_evidence_reference)) NOT BETWEEN 1 AND 256
     OR p_event_key IS NULL OR p_event_key !~ '^[A-Za-z0-9._-]{16,128}$' THEN
    RAISE EXCEPTION 'COMPANY_BENEFICIARY_EVIDENCE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  SELECT company_id INTO v_company FROM public.company_verified_beneficiaries WHERE id = p_beneficiary_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'COMPANY_BENEFICIARY_NOT_FOUND' USING ERRCODE = 'P0002'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('beneficiary-company:' || v_company::text, 0));
  SELECT * INTO v_row FROM public.company_verified_beneficiaries WHERE id = p_beneficiary_id FOR UPDATE;
  SELECT * INTO v_prior FROM public.company_beneficiary_events WHERE beneficiary_id = p_beneficiary_id AND event_key = p_event_key;
  IF FOUND THEN
    IF v_prior.actor_id IS DISTINCT FROM v_actor OR v_prior.action IS DISTINCT FROM p_action
       OR v_prior.reason IS DISTINCT FROM btrim(p_reason) OR v_prior.evidence_reference IS DISTINCT FROM btrim(p_evidence_reference) THEN
      RAISE EXCEPTION 'COMPANY_BENEFICIARY_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN jsonb_build_object('beneficiary_id', p_beneficiary_id, 'state', v_row.state, 'already_applied', true);
  END IF;
  IF v_row.submitted_by = v_actor THEN
    RAISE EXCEPTION 'COMPANY_BENEFICIARY_SELF_VERIFICATION_DENIED' USING ERRCODE = '42501';
  END IF;
  IF p_action = 'verify' AND v_row.state = 'pending' THEN
    v_next := 'verified';
  ELSIF p_action = 'reject' AND v_row.state = 'pending' THEN
    v_next := 'rejected';
  ELSIF p_action = 'revoke' AND v_row.state = 'verified' THEN
    IF EXISTS (SELECT 1 FROM public.wallet_withdrawal_requests w
                WHERE w.beneficiary_id = p_beneficiary_id AND w.status IN ('requested','reserved','payout_pending')) THEN
      RAISE EXCEPTION 'COMPANY_BENEFICIARY_IN_USE' USING ERRCODE = '55000';
    END IF;
    v_next := 'revoked';
  ELSE
    RAISE EXCEPTION 'COMPANY_BENEFICIARY_TRANSITION_DENIED' USING ERRCODE = '55000';
  END IF;
  UPDATE public.company_verified_beneficiaries
     SET state = v_next, decided_by = v_actor, decided_at = statement_timestamp(),
         decision_reason = btrim(p_reason), decision_evidence_reference = btrim(p_evidence_reference)
   WHERE id = p_beneficiary_id;
  INSERT INTO public.company_beneficiary_events(beneficiary_id, event_key, action, state_after, actor_id, reason, evidence_reference)
  VALUES (p_beneficiary_id, p_event_key, p_action, v_next, v_actor, btrim(p_reason), btrim(p_evidence_reference));
  RETURN jsonb_build_object('beneficiary_id', p_beneficiary_id, 'state', v_next, 'already_applied', false);
END;
$$;
REVOKE ALL ON FUNCTION public.decide_company_beneficiary_v1(uuid,text,text,text,text) FROM PUBLIC, anon, authenticated, service_role;
-- Held: not granted until activation review.

CREATE FUNCTION public.list_company_beneficiaries_finance_v1(p_company_id uuid)
RETURNS TABLE(beneficiary_id uuid, account_holder_name text, bank_name text, ifsc text, account_last4 text,
              proof_reference text, state text, submitted_at timestamptz, decided_at timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_actor uuid := auth.uid(); v_role text;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','FINANCE_EXEC','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'COMPANY_BENEFICIARY_FINANCE_REQUIRED' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY SELECT b.id, b.account_holder_name, b.bank_name, b.ifsc, b.account_last4, b.proof_reference, b.state, b.submitted_at, b.decided_at
    FROM public.company_verified_beneficiaries b WHERE b.company_id = p_company_id ORDER BY b.submitted_at DESC, b.id LIMIT 100;
END;
$$;
REVOKE ALL ON FUNCTION public.list_company_beneficiaries_finance_v1(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.list_company_beneficiaries_finance_v1(uuid) TO authenticated;

-- Wallet withdrawals reference a verified beneficiary of the same company instead of free text.
ALTER TABLE public.wallet_withdrawal_requests ADD COLUMN beneficiary_id uuid REFERENCES public.company_verified_beneficiaries(id);
-- NOT VALID: enforced for every new or changed row; no withdrawal rows can predate this because the RPCs were never granted.
ALTER TABLE public.wallet_withdrawal_requests
  ADD CONSTRAINT wallet_withdrawal_requests_beneficiary_required CHECK (beneficiary_id IS NOT NULL) NOT VALID;
CREATE INDEX wallet_withdrawal_requests_beneficiary_idx ON public.wallet_withdrawal_requests (beneficiary_id);

DROP FUNCTION public.request_wallet_withdrawal_v1(bigint, text, text);
CREATE FUNCTION public.request_wallet_withdrawal_v1(
  p_amount_minor bigint, p_beneficiary_id uuid, p_idempotency_key text
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_actor uuid := auth.uid(); v_company uuid; v_row public.wallet_withdrawal_requests%ROWTYPE;
  v_beneficiary public.company_verified_beneficiaries%ROWTYPE; v_open_minor bigint; v_descriptor text;
BEGIN
  IF v_actor IS NULL THEN RAISE EXCEPTION 'WALLET_WITHDRAWAL_AUTH_REQUIRED' USING ERRCODE = '42501'; END IF;
  v_company := public.customer_buyer_eligible_company_id();
  IF v_company IS NULL THEN RAISE EXCEPTION 'WALLET_WITHDRAWAL_COMPANY_REQUIRED' USING ERRCODE = '42501'; END IF;
  IF p_amount_minor IS NULL OR p_amount_minor NOT BETWEEN 1 AND 9007199254740991 OR p_beneficiary_id IS NULL
     OR p_idempotency_key IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9._-]{16,128}$' THEN
    RAISE EXCEPTION 'WALLET_WITHDRAWAL_EVIDENCE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('wallet-company:' || v_company::text, 0));
  SELECT * INTO v_row FROM public.wallet_withdrawal_requests WHERE company_id = v_company AND request_key = p_idempotency_key;
  IF FOUND THEN
    IF v_row.requested_by IS DISTINCT FROM v_actor OR v_row.amount_minor IS DISTINCT FROM p_amount_minor
       OR v_row.beneficiary_id IS DISTINCT FROM p_beneficiary_id THEN
      RAISE EXCEPTION 'WALLET_WITHDRAWAL_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN v_row.id;
  END IF;
  -- Lock the beneficiary row so it cannot be revoked between this check and the insert.
  SELECT * INTO v_beneficiary FROM public.company_verified_beneficiaries
   WHERE id = p_beneficiary_id AND company_id = v_company FOR SHARE;
  IF NOT FOUND OR v_beneficiary.state <> 'verified' THEN
    RAISE EXCEPTION 'WALLET_WITHDRAWAL_BENEFICIARY_NOT_VERIFIED' USING ERRCODE = '42501';
  END IF;
  -- Open requests that are not yet reserved still count against the spendable balance.
  SELECT COALESCE(sum(amount_minor), 0) INTO v_open_minor FROM public.wallet_withdrawal_requests
   WHERE company_id = v_company AND status = 'requested';
  IF public.get_wallet_balance_v1(v_company) * 100 < (p_amount_minor + v_open_minor)::numeric THEN
    RAISE EXCEPTION 'WALLET_INSUFFICIENT_BALANCE' USING ERRCODE = '55000';
  END IF;
  v_descriptor := left(v_beneficiary.account_holder_name, 60) || ' / ' || v_beneficiary.bank_name || ' / ****' || v_beneficiary.account_last4;
  INSERT INTO public.wallet_withdrawal_requests(company_id, amount_minor, requested_by, destination_reference, request_key, beneficiary_id)
  VALUES (v_company, p_amount_minor, v_actor, v_descriptor, p_idempotency_key, p_beneficiary_id)
  RETURNING * INTO v_row;
  RETURN v_row.id;
END;
$$;
REVOKE ALL ON FUNCTION public.request_wallet_withdrawal_v1(bigint,uuid,text) FROM PUBLIC, anon, authenticated, service_role;
-- Held pending activation review, like the previous signature.

-- Same transitions as before, with the beneficiary re-verified under a row lock before any reservation or payout
-- authorization. AAL2 and Finance authority still come from assert_credit_actor_v1.
CREATE OR REPLACE FUNCTION public.decide_wallet_withdrawal_v1(
  p_request_id uuid, p_action text, p_reason text, p_evidence_reference text,
  p_event_key text, p_bank_reference text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_actor uuid := auth.uid(); v_role text; v_company uuid; v_row public.wallet_withdrawal_requests%ROWTYPE;
  v_prior public.wallet_withdrawal_events%ROWTYPE; v_entry uuid; v_next text; v_beneficiary_state text;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'WALLET_WITHDRAWAL_APPROVER_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_action IS NULL OR p_action NOT IN ('reserve','reject','authorize_payout','confirm_paid','confirm_failed','cancel')
     OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 512
     OR p_evidence_reference IS NULL OR length(btrim(p_evidence_reference)) NOT BETWEEN 1 AND 256
     OR p_event_key IS NULL OR p_event_key !~ '^[A-Za-z0-9._-]{16,128}$'
     OR (p_action = 'confirm_paid' AND (p_bank_reference IS NULL OR length(btrim(p_bank_reference)) NOT BETWEEN 1 AND 128))
     OR (p_action <> 'confirm_paid' AND p_bank_reference IS NOT NULL) THEN
    RAISE EXCEPTION 'WALLET_WITHDRAWAL_EVIDENCE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  SELECT company_id INTO v_company FROM public.wallet_withdrawal_requests WHERE id = p_request_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'WALLET_WITHDRAWAL_NOT_FOUND' USING ERRCODE = 'P0002'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('wallet-company:' || v_company::text, 0));
  SELECT * INTO v_row FROM public.wallet_withdrawal_requests WHERE id = p_request_id FOR UPDATE;
  SELECT * INTO v_prior FROM public.wallet_withdrawal_events WHERE request_id = p_request_id AND event_key = p_event_key;
  IF FOUND THEN
    IF v_prior.actor_id IS DISTINCT FROM v_actor OR v_prior.action IS DISTINCT FROM p_action
       OR v_prior.reason IS DISTINCT FROM btrim(p_reason) OR v_prior.evidence_reference IS DISTINCT FROM btrim(p_evidence_reference)
       OR v_prior.bank_reference IS DISTINCT FROM upper(btrim(p_bank_reference)) THEN
      RAISE EXCEPTION 'WALLET_WITHDRAWAL_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN jsonb_build_object('request_id', p_request_id, 'status', v_row.status, 'already_applied', true);
  END IF;
  IF v_row.requested_by = v_actor THEN RAISE EXCEPTION 'WALLET_WITHDRAWAL_SELF_APPROVAL_DENIED' USING ERRCODE = '42501'; END IF;
  IF p_action IN ('reserve','authorize_payout') THEN
    SELECT state INTO v_beneficiary_state FROM public.company_verified_beneficiaries
     WHERE id = v_row.beneficiary_id AND company_id = v_company FOR SHARE;
    IF NOT FOUND OR v_beneficiary_state <> 'verified' THEN
      RAISE EXCEPTION 'WALLET_WITHDRAWAL_BENEFICIARY_NOT_VERIFIED' USING ERRCODE = '42501';
    END IF;
  END IF;
  IF p_action = 'reject' AND v_row.status = 'requested' THEN
    v_next := 'rejected';
  ELSIF p_action = 'reserve' AND v_row.status = 'requested' THEN
    SELECT entry_id INTO STRICT v_entry FROM public.record_wallet_entry_v1(
      v_company, 'debit', v_row.amount_minor::numeric / 100, 'INR', NULL, NULL, NULL,
      'WALLET_WITHDRAWAL', p_request_id::text, 'Wallet withdrawal reservation',
      'wallet-withdrawal:' || p_request_id::text, 'withdrawal-reserve:' || p_request_id::text, v_actor);
    UPDATE public.wallet_withdrawal_requests SET reserve_entry_id = v_entry, approved_by = v_actor, status = 'reserved' WHERE id = p_request_id;
    v_next := 'reserved';
  ELSIF p_action = 'cancel' AND v_row.status = 'reserved' THEN
    -- Finance learns before any payout is authorized that the withdrawal must not proceed (for example the account has
    -- closed). The reservation is released exactly once; this is not a payout authorization and not a bank outcome.
    SELECT entry_id INTO STRICT v_entry FROM public.record_wallet_entry_v1(
      v_company, 'credit', v_row.amount_minor::numeric / 100, 'INR', NULL, NULL, NULL,
      'WALLET_WITHDRAWAL_RELEASE', p_request_id::text, 'Withdrawal cancelled before payout; reservation released',
      'wallet-withdrawal:' || p_request_id::text, 'withdrawal-cancel:' || p_request_id::text, v_actor);
    UPDATE public.wallet_withdrawal_requests SET release_entry_id = v_entry, status = 'cancelled' WHERE id = p_request_id;
    v_next := 'cancelled';
  ELSIF p_action = 'authorize_payout' AND v_row.status = 'reserved' THEN
    IF v_row.approved_by = v_actor THEN RAISE EXCEPTION 'WALLET_WITHDRAWAL_INDEPENDENT_PAYOUT_REQUIRED' USING ERRCODE = '42501'; END IF;
    UPDATE public.wallet_withdrawal_requests SET payout_authorized_by = v_actor, status = 'payout_pending' WHERE id = p_request_id;
    v_next := 'payout_pending';
  ELSIF p_action IN ('confirm_paid','confirm_failed') AND v_row.status = 'payout_pending' THEN
    IF v_row.payout_authorized_by = v_actor THEN RAISE EXCEPTION 'WALLET_WITHDRAWAL_INDEPENDENT_OUTCOME_REQUIRED' USING ERRCODE = '42501'; END IF;
    IF p_action = 'confirm_paid' THEN
      UPDATE public.wallet_withdrawal_requests SET bank_reference = upper(btrim(p_bank_reference)), status = 'paid' WHERE id = p_request_id;
      v_next := 'paid';
    ELSE
      SELECT entry_id INTO STRICT v_entry FROM public.record_wallet_entry_v1(
        v_company, 'credit', v_row.amount_minor::numeric / 100, 'INR', NULL, NULL, NULL,
        'WALLET_WITHDRAWAL_RELEASE', p_request_id::text, 'Verified failed withdrawal reservation release',
        'wallet-withdrawal:' || p_request_id::text, 'withdrawal-release:' || p_request_id::text, v_actor);
      UPDATE public.wallet_withdrawal_requests SET release_entry_id = v_entry, status = 'payout_failed' WHERE id = p_request_id;
      v_next := 'payout_failed';
    END IF;
  ELSE
    RAISE EXCEPTION 'WALLET_WITHDRAWAL_TRANSITION_DENIED' USING ERRCODE = '55000';
  END IF;
  IF v_next = 'rejected' THEN UPDATE public.wallet_withdrawal_requests SET status = v_next WHERE id = p_request_id; END IF;
  INSERT INTO public.wallet_withdrawal_events(request_id, event_key, action, status_after, actor_id, reason, evidence_reference, bank_reference)
  VALUES (p_request_id, p_event_key, p_action, v_next, v_actor, btrim(p_reason), btrim(p_evidence_reference), upper(btrim(p_bank_reference)));
  RETURN jsonb_build_object('request_id', p_request_id, 'status', v_next, 'already_applied', false);
END;
$$;
REVOKE ALL ON FUNCTION public.decide_wallet_withdrawal_v1(uuid,text,text,text,text,text) FROM PUBLIC, anon, authenticated, service_role;

-- Finance needs the exact beneficiary a withdrawal is bound to: two verified accounts can share holder, bank and last four
-- digits, so the masked descriptor is for display only. Versioned beside v1, which keeps its shape.
CREATE FUNCTION public.list_wallet_withdrawals_finance_v2(p_company_id uuid)
RETURNS TABLE(request_id uuid, amount_minor bigint, status text, requested_at timestamptz, destination_reference text,
              beneficiary_id uuid, beneficiary_proof_reference text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_actor uuid := auth.uid(); v_role text;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','FINANCE_EXEC','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'WALLET_WITHDRAWAL_FINANCE_REQUIRED' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY SELECT w.id, w.amount_minor, w.status, w.requested_at, w.destination_reference, w.beneficiary_id, b.proof_reference
    FROM public.wallet_withdrawal_requests w LEFT JOIN public.company_verified_beneficiaries b ON b.id = w.beneficiary_id
   WHERE w.company_id = p_company_id ORDER BY w.requested_at DESC, w.id LIMIT 100;
END;
$$;
REVOKE ALL ON FUNCTION public.list_wallet_withdrawals_finance_v2(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.list_wallet_withdrawals_finance_v2(uuid) TO authenticated;
