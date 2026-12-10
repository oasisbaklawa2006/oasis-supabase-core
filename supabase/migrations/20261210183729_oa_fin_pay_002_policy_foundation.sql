-- OA-FIN-PAY-002: governed policy registry and exact-paise foundations.
-- Additive only. Registry entries are staged; existing checkout/clearance is not switched here.
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

CREATE TABLE public.company_commercial_policies (
  company_id uuid NOT NULL REFERENCES public.companies(id),
  version bigint NOT NULL CHECK (version > 0),
  advance_tier text NOT NULL CHECK (advance_tier IN ('zero','general','priority')),
  production_without_advance boolean NOT NULL,
  transfer_window_seconds integer NOT NULL DEFAULT 86400 CHECK (transfer_window_seconds = 86400),
  policy_rule_version text NOT NULL DEFAULT 'OA-FIN-PAY-002' CHECK (policy_rule_version = 'OA-FIN-PAY-002'),
  approved_by uuid NOT NULL REFERENCES auth.users(id),
  approved_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  reason text NOT NULL CHECK (length(btrim(reason)) > 0),
  evidence_reference text NOT NULL CHECK (length(btrim(evidence_reference)) > 0),
  idempotency_key text NOT NULL CHECK (length(idempotency_key) BETWEEN 16 AND 128 AND idempotency_key = btrim(idempotency_key)),
  PRIMARY KEY (company_id, version),
  UNIQUE (company_id, idempotency_key),
  CHECK (advance_tier <> 'priority' OR NOT production_without_advance)
);
ALTER TABLE public.company_commercial_policies ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.company_commercial_policies FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.prevent_company_commercial_policy_rewrite_v1()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, public
AS $$
BEGIN
  RAISE EXCEPTION 'COMPANY_COMMERCIAL_POLICY_IMMUTABLE' USING ERRCODE = '55000';
END;
$$;
REVOKE ALL ON FUNCTION public.prevent_company_commercial_policy_rewrite_v1() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER company_commercial_policy_immutable
  BEFORE UPDATE OR DELETE ON public.company_commercial_policies
  FOR EACH ROW EXECUTE FUNCTION public.prevent_company_commercial_policy_rewrite_v1();

-- This pure helper works in paise, not approximate floating-point currency.
-- If a small order's rounded requirement exceeds order value, the caller must
-- stop policy activation for that order and obtain an approved exception.
CREATE FUNCTION public.calculate_company_advance_minor_v1(p_value_minor bigint, p_tier text)
RETURNS bigint LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, public
AS $$
BEGIN
  IF p_value_minor IS NULL OR p_value_minor < 0 OR p_tier IS NULL THEN
    RAISE EXCEPTION 'INVALID_COMPANY_ADVANCE_INPUT' USING ERRCODE = '22023';
  END IF;
  CASE p_tier
    WHEN 'zero' THEN RETURN 0;
    WHEN 'general' THEN RETURN (ceil(p_value_minor::numeric * 3 / 500000) * 50000)::bigint;
    WHEN 'priority' THEN RETURN p_value_minor;
    ELSE RAISE EXCEPTION 'INVALID_COMPANY_ADVANCE_TIER' USING ERRCODE = '22023';
  END CASE;
END;
$$;
REVOKE ALL ON FUNCTION public.calculate_company_advance_minor_v1(bigint,text) FROM PUBLIC, anon, authenticated, service_role;

-- The existing Core long-term credit management role + AAL2 boundary is
-- intentionally reused. No buyer-supplied identity and no unrestricted writes.
CREATE FUNCTION public.publish_company_commercial_policy_v1(
  p_company_id uuid, p_expected_version bigint, p_tier text,
  p_production_without_advance boolean, p_reason text, p_evidence_reference text,
  p_idempotency_key text
) RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_actor uuid := auth.uid();
  v_role text;
  v_current bigint;
  v_existing public.company_commercial_policies%ROWTYPE;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'LONG_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('OWNER','ADMIN','SUPER_ADMIN') THEN
    RAISE EXCEPTION 'COMMERCIAL_POLICY_MANAGEMENT_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_company_id IS NULL OR p_expected_version IS NULL OR p_expected_version < 0
    OR p_tier IS NULL OR p_tier NOT IN ('zero','general','priority')
    OR p_production_without_advance IS NULL
    OR (p_tier = 'priority' AND p_production_without_advance)
    OR nullif(btrim(p_reason),'') IS NULL OR nullif(btrim(p_evidence_reference),'') IS NULL
    OR p_idempotency_key IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9._-]{16,128}$' THEN
    RAISE EXCEPTION 'COMMERCIAL_POLICY_EVIDENCE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  PERFORM 1 FROM public.companies WHERE id = p_company_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'COMPANY_NOT_FOUND' USING ERRCODE = 'P0001'; END IF;
  SELECT * INTO v_existing FROM public.company_commercial_policies
    WHERE company_id = p_company_id AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF v_existing.approved_by IS DISTINCT FROM v_actor
      OR v_existing.version IS DISTINCT FROM p_expected_version + 1
      OR v_existing.advance_tier IS DISTINCT FROM p_tier
      OR v_existing.production_without_advance IS DISTINCT FROM p_production_without_advance
      OR v_existing.reason IS DISTINCT FROM btrim(p_reason)
      OR v_existing.evidence_reference IS DISTINCT FROM btrim(p_evidence_reference) THEN
      RAISE EXCEPTION 'COMMERCIAL_POLICY_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN v_existing.version;
  END IF;
  SELECT coalesce(max(version),0) INTO v_current
    FROM public.company_commercial_policies WHERE company_id = p_company_id;
  IF v_current IS DISTINCT FROM p_expected_version THEN
    RAISE EXCEPTION 'COMMERCIAL_POLICY_VERSION_CONFLICT' USING ERRCODE = '40001';
  END IF;
  INSERT INTO public.company_commercial_policies(
    company_id, version, advance_tier, production_without_advance,
    approved_by, reason, evidence_reference, idempotency_key
  ) VALUES (
    p_company_id, v_current + 1, p_tier, p_production_without_advance,
    v_actor, btrim(p_reason), btrim(p_evidence_reference), p_idempotency_key
  );
  RETURN v_current + 1;
END;
$$;
-- Publication records a staged policy version only. No existing accepted order is changed.
-- Checkout activation must be a separately reviewed writer integration.
REVOKE ALL ON FUNCTION public.publish_company_commercial_policy_v1(uuid,bigint,text,boolean,text,text,text) FROM PUBLIC, anon, authenticated, service_role;

-- The accepted-order window is separate from quote expiry and is not a payment
-- rejection rule. This helper must consume the trusted server acceptance time.
CREATE FUNCTION public.accepted_order_transfer_expires_at_v1(p_accepted_at timestamptz)
RETURNS timestamptz LANGUAGE sql IMMUTABLE STRICT
SET search_path = pg_catalog, public
AS $$ SELECT p_accepted_at + interval '24 hours' $$;
REVOKE ALL ON FUNCTION public.accepted_order_transfer_expires_at_v1(timestamptz) FROM PUBLIC, anon, authenticated, service_role;


GRANT EXECUTE ON FUNCTION public.publish_company_commercial_policy_v1(uuid,bigint,text,boolean,text,text,text) TO authenticated;

CREATE FUNCTION public.get_company_commercial_policy_v1(p_company_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_actor uuid := auth.uid(); v_role text; v_policy public.company_commercial_policies%ROWTYPE;
BEGIN
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','FINANCE_EXEC','ADMIN','SUPER_ADMIN','OWNER') THEN
    RAISE EXCEPTION 'COMMERCIAL_POLICY_FINANCE_REQUIRED' USING ERRCODE = '42501';
  END IF;
  PERFORM 1 FROM public.companies WHERE id = p_company_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'COMPANY_NOT_FOUND' USING ERRCODE = 'P0001'; END IF;
  SELECT * INTO v_policy FROM public.company_commercial_policies
   WHERE company_id = p_company_id ORDER BY version DESC LIMIT 1;
  RETURN jsonb_build_object('contract','OA-FIN-PAY-002','company_id',p_company_id,
    'version',coalesce(v_policy.version,0),'advance_tier',coalesce(v_policy.advance_tier,'general'),
    'production_without_advance',coalesce(v_policy.production_without_advance,false),
    'transfer_window_seconds',86400,'runtime_effective',false,
    'approval_at',v_policy.approved_at,'reason',v_policy.reason);
END;
$$;
REVOKE ALL ON FUNCTION public.get_company_commercial_policy_v1(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_company_commercial_policy_v1(uuid) TO authenticated;

-- Pure SQL facts for exact-paise variance, no posting or auto-refund capability.
CREATE FUNCTION public.calculate_receipt_variance_minor_v1(p_received bigint,p_payable bigint)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, public
AS $$
BEGIN
  IF p_received IS NULL OR p_payable IS NULL OR p_received < 0 OR p_payable < 0 THEN
    RAISE EXCEPTION 'INVALID_RECEIPT_VARIANCE_INPUT' USING ERRCODE = '22023';
  END IF;
  RETURN jsonb_build_object('applied_minor',least(p_received,p_payable),
    'remaining_minor',greatest(0,p_payable-p_received),
    'wallet_minor',greatest(0,p_received-p_payable),'auto_refund_minor',0);
END;
$$;
REVOKE ALL ON FUNCTION public.calculate_receipt_variance_minor_v1(bigint,bigint) FROM PUBLIC, anon, authenticated, service_role;

-- Facts-only statutory cash check; callers MUST supply authoritative aggregates
-- under payer/transaction/event locks. This helper does not authorize collection.
CREATE FUNCTION public.cash_aggregate_eligible_minor_v1(
  p_proposed bigint,p_daily bigint,p_transaction bigint,p_event bigint,p_complete boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, public
AS $$
SELECT coalesce(p_complete IS TRUE AND p_proposed > 0
  AND p_daily >= 0 AND p_transaction >= 0 AND p_event >= 0
  AND p_daily::numeric+p_proposed < 20000000
  AND p_transaction::numeric+p_proposed < 20000000
  AND p_event::numeric+p_proposed < 20000000,false)
$$;
REVOKE ALL ON FUNCTION public.cash_aggregate_eligible_minor_v1(bigint,bigint,bigint,bigint,boolean) FROM PUBLIC, anon, authenticated, service_role;

-- Provider-neutral capability seam. No external credentials, network calls,
-- payment reservations or provider activation in this migration.
CREATE FUNCTION public.finance_collection_provider_capabilities_v1()
RETURNS jsonb LANGUAGE sql STABLE SET search_path = pg_catalog, public
AS $$
SELECT jsonb_build_object('contract','OA-FIN-PAY-002','provider_enabled',false,
  'online_available',false,'van_available',false,'provider_required_for_order',false,
  'provider_required_for_production',false,'provider_required_for_offline_collection',false)
$$;
REVOKE ALL ON FUNCTION public.finance_collection_provider_capabilities_v1() FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.finance_collection_provider_capabilities_v1() TO authenticated;

-- Wallet withdrawal: request is not a debit. Approval atomically reserves by
-- posting an unbound canonical wallet debit; no second balance table.
-- Bank payout is performed outside Appverse only after independent approval.
-- This draft records independently verified evidence, not a bank API call.
CREATE TABLE public.wallet_withdrawal_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id),
  amount_minor bigint NOT NULL CHECK(amount_minor BETWEEN 1 AND 9007199254740991),
  requested_by uuid NOT NULL REFERENCES auth.users(id),
  destination_reference text NOT NULL CHECK(length(btrim(destination_reference)) BETWEEN 1 AND 256),
  request_key text NOT NULL CHECK(request_key ~ '^[A-Za-z0-9._-]{16,128}$'),
  requested_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  status text NOT NULL DEFAULT 'requested' CHECK(status IN ('requested','rejected','reserved','payout_pending','paid','payout_failed')),
  reserve_entry_id uuid UNIQUE REFERENCES public.wallet_transactions(id),
  release_entry_id uuid UNIQUE REFERENCES public.wallet_transactions(id),
  approved_by uuid REFERENCES auth.users(id),
  payout_authorized_by uuid REFERENCES auth.users(id),
  bank_reference text UNIQUE,
  UNIQUE(company_id,request_key),
  CHECK ((status IN ('requested','rejected')) = (reserve_entry_id IS NULL)),
  CHECK ((reserve_entry_id IS NULL) = (approved_by IS NULL)),
  CHECK ((status IN ('payout_pending','paid','payout_failed')) = (payout_authorized_by IS NOT NULL)),
  CHECK ((status = 'paid') = (bank_reference IS NOT NULL)),
  CHECK ((status = 'payout_failed') = (release_entry_id IS NOT NULL))
);
ALTER TABLE public.wallet_withdrawal_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.wallet_withdrawal_requests FROM PUBLIC, anon, authenticated, service_role;

CREATE TABLE public.wallet_withdrawal_events (
  request_id uuid NOT NULL REFERENCES public.wallet_withdrawal_requests(id),
  event_key text NOT NULL CHECK(event_key ~ '^[A-Za-z0-9._-]{16,128}$'),
  action text NOT NULL CHECK(action IN ('reserve','reject','authorize_payout','confirm_paid','confirm_failed')),
  status_after text NOT NULL,
  actor_id uuid NOT NULL REFERENCES auth.users(id),
  reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 512),
  evidence_reference text NOT NULL CHECK(length(btrim(evidence_reference)) BETWEEN 1 AND 256),
  bank_reference text,
  created_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  PRIMARY KEY(request_id,event_key)
);
ALTER TABLE public.wallet_withdrawal_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.wallet_withdrawal_events FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER wallet_withdrawal_event_immutable BEFORE UPDATE OR DELETE ON public.wallet_withdrawal_events
 FOR EACH ROW EXECUTE FUNCTION public.prevent_company_commercial_policy_rewrite_v1();

CREATE FUNCTION public.request_wallet_withdrawal_v1(
 p_amount_minor bigint,p_destination_reference text,p_idempotency_key text
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_actor uuid:=auth.uid(); v_company uuid; v_row public.wallet_withdrawal_requests%ROWTYPE;
BEGIN
 IF v_actor IS NULL THEN RAISE EXCEPTION 'WALLET_WITHDRAWAL_AUTH_REQUIRED' USING ERRCODE='42501'; END IF;
 v_company:=public.customer_buyer_eligible_company_id();
 IF v_company IS NULL THEN RAISE EXCEPTION 'WALLET_WITHDRAWAL_COMPANY_REQUIRED' USING ERRCODE='42501'; END IF;
 IF p_amount_minor IS NULL OR p_amount_minor NOT BETWEEN 1 AND 9007199254740991
   OR p_destination_reference IS NULL OR length(btrim(p_destination_reference)) NOT BETWEEN 1 AND 256
   OR p_idempotency_key IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9._-]{16,128}$' THEN
   RAISE EXCEPTION 'WALLET_WITHDRAWAL_EVIDENCE_REQUIRED' USING ERRCODE='22023';
 END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('wallet-company:'||v_company::text,0));
 SELECT * INTO v_row FROM public.wallet_withdrawal_requests
   WHERE company_id=v_company AND request_key=p_idempotency_key;
 IF FOUND THEN
   IF v_row.requested_by IS DISTINCT FROM v_actor OR v_row.amount_minor IS DISTINCT FROM p_amount_minor
     OR v_row.destination_reference IS DISTINCT FROM btrim(p_destination_reference) THEN
     RAISE EXCEPTION 'WALLET_WITHDRAWAL_IDEMPOTENCY_CONFLICT' USING ERRCODE='23505';
   END IF;
   RETURN v_row.id;
 END IF;
 IF public.get_wallet_balance_v1(v_company) < p_amount_minor::numeric/100 THEN
   RAISE EXCEPTION 'WALLET_INSUFFICIENT_BALANCE' USING ERRCODE='55000';
 END IF;
 INSERT INTO public.wallet_withdrawal_requests(company_id,amount_minor,requested_by,destination_reference,request_key)
 VALUES(v_company,p_amount_minor,v_actor,btrim(p_destination_reference),p_idempotency_key)
 RETURNING * INTO v_row;
 RETURN v_row.id;
END;
$$;
REVOKE ALL ON FUNCTION public.request_wallet_withdrawal_v1(bigint,text,text) FROM PUBLIC, anon, authenticated, service_role;
-- Request execution held until the end-to-end payout and cancellation lane is certified.

CREATE FUNCTION public.decide_wallet_withdrawal_v1(
 p_request_id uuid,p_action text,p_reason text,p_evidence_reference text,
 p_event_key text,p_bank_reference text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public,auth
AS $$
DECLARE v_actor uuid:=auth.uid(); v_role text; v_company uuid; v_row public.wallet_withdrawal_requests%ROWTYPE;
 v_prior public.wallet_withdrawal_events%ROWTYPE; v_entry uuid; v_next text;
BEGIN
 v_role:=public.assert_credit_actor_v1(v_actor,'SHORT_TERM');
 IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','ADMIN','SUPER_ADMIN','OWNER') THEN
   RAISE EXCEPTION 'WALLET_WITHDRAWAL_APPROVER_REQUIRED' USING ERRCODE='42501';
 END IF;
 IF p_action IS NULL OR p_action NOT IN ('reserve','reject','authorize_payout','confirm_paid','confirm_failed')
   OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 512
   OR p_evidence_reference IS NULL OR length(btrim(p_evidence_reference)) NOT BETWEEN 1 AND 256
   OR p_event_key IS NULL OR p_event_key !~ '^[A-Za-z0-9._-]{16,128}$'
   OR (p_action='confirm_paid' AND (p_bank_reference IS NULL OR length(btrim(p_bank_reference)) NOT BETWEEN 1 AND 128))
   OR (p_action<>'confirm_paid' AND p_bank_reference IS NOT NULL) THEN
   RAISE EXCEPTION 'WALLET_WITHDRAWAL_EVIDENCE_REQUIRED' USING ERRCODE='22023';
 END IF;
 SELECT company_id INTO v_company FROM public.wallet_withdrawal_requests WHERE id=p_request_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'WALLET_WITHDRAWAL_NOT_FOUND' USING ERRCODE='P0002'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('wallet-company:'||v_company::text,0));
 SELECT * INTO v_row FROM public.wallet_withdrawal_requests WHERE id=p_request_id FOR UPDATE;
 SELECT * INTO v_prior FROM public.wallet_withdrawal_events WHERE request_id=p_request_id AND event_key=p_event_key;
 IF FOUND THEN
   IF v_prior.actor_id IS DISTINCT FROM v_actor OR v_prior.action IS DISTINCT FROM p_action
     OR v_prior.reason IS DISTINCT FROM btrim(p_reason) OR v_prior.evidence_reference IS DISTINCT FROM btrim(p_evidence_reference)
     OR v_prior.bank_reference IS DISTINCT FROM upper(btrim(p_bank_reference)) THEN
     RAISE EXCEPTION 'WALLET_WITHDRAWAL_IDEMPOTENCY_CONFLICT' USING ERRCODE='23505';
   END IF;
   RETURN jsonb_build_object('request_id',p_request_id,'status',v_row.status,'already_applied',true);
 END IF;
 IF v_row.requested_by=v_actor THEN RAISE EXCEPTION 'WALLET_WITHDRAWAL_SELF_APPROVAL_DENIED' USING ERRCODE='42501'; END IF;
 IF p_action='reject' AND v_row.status='requested' THEN
   v_next:='rejected';
 ELSIF p_action='reserve' AND v_row.status='requested' THEN
   SELECT entry_id INTO STRICT v_entry FROM public.record_wallet_entry_v1(
     v_company,'debit',v_row.amount_minor::numeric/100,'INR',NULL,NULL,NULL,
     'WALLET_WITHDRAWAL',p_request_id::text,'Wallet withdrawal reservation',
     'wallet-withdrawal:'||p_request_id::text,'withdrawal-reserve:'||p_request_id::text,v_actor);
   UPDATE public.wallet_withdrawal_requests SET reserve_entry_id=v_entry,approved_by=v_actor,status='reserved' WHERE id=p_request_id;
   v_next:='reserved';
 ELSIF p_action='authorize_payout' AND v_row.status='reserved' THEN
   IF v_row.approved_by=v_actor THEN RAISE EXCEPTION 'WALLET_WITHDRAWAL_INDEPENDENT_PAYOUT_REQUIRED' USING ERRCODE='42501'; END IF;
   -- Evidence must reference independent verification of the beneficiary.
   -- No bank instruction is issued by this RPC.
   UPDATE public.wallet_withdrawal_requests SET payout_authorized_by=v_actor,status='payout_pending' WHERE id=p_request_id;
   v_next:='payout_pending';
 ELSIF p_action IN ('confirm_paid','confirm_failed') AND v_row.status='payout_pending' THEN
   IF v_row.payout_authorized_by=v_actor THEN RAISE EXCEPTION 'WALLET_WITHDRAWAL_INDEPENDENT_OUTCOME_REQUIRED' USING ERRCODE='42501'; END IF;
   IF p_action='confirm_paid' THEN
     UPDATE public.wallet_withdrawal_requests SET bank_reference=upper(btrim(p_bank_reference)),status='paid' WHERE id=p_request_id;
     v_next:='paid';
   ELSE
     -- A confirmed failed bank payout restores the exact reservation once.
     -- An unknown outcome MUST remain pending, not be treated as failed.
     SELECT entry_id INTO STRICT v_entry FROM public.record_wallet_entry_v1(
       v_company,'credit',v_row.amount_minor::numeric/100,'INR',NULL,NULL,NULL,
       'WALLET_WITHDRAWAL_RELEASE',p_request_id::text,'Verified failed withdrawal reservation release',
       'wallet-withdrawal:'||p_request_id::text,'withdrawal-release:'||p_request_id::text,v_actor);
     UPDATE public.wallet_withdrawal_requests SET release_entry_id=v_entry,status='payout_failed' WHERE id=p_request_id;
     v_next:='payout_failed';
   END IF;
 ELSE
   RAISE EXCEPTION 'WALLET_WITHDRAWAL_TRANSITION_DENIED' USING ERRCODE='55000';
 END IF;
 IF v_next='rejected' THEN UPDATE public.wallet_withdrawal_requests SET status=v_next WHERE id=p_request_id; END IF;
 INSERT INTO public.wallet_withdrawal_events(request_id,event_key,action,status_after,actor_id,reason,evidence_reference,bank_reference)
 VALUES(p_request_id,p_event_key,p_action,v_next,v_actor,btrim(p_reason),btrim(p_evidence_reference),upper(btrim(p_bank_reference)));
 RETURN jsonb_build_object('request_id',p_request_id,'status',v_next,'already_applied',false);
END;
$$;
REVOKE ALL ON FUNCTION public.decide_wallet_withdrawal_v1(uuid,text,text,text,text,text) FROM PUBLIC, anon, authenticated, service_role;
-- Intentionally not granted until verified beneficiary evidence, bank outcome
-- authority, reservation cancellation and integration/concurrency tests close.

CREATE FUNCTION public.list_wallet_withdrawals_finance_v1(p_company_id uuid)
RETURNS TABLE(request_id uuid,amount_minor bigint,status text,requested_at timestamptz,destination_reference text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,public,auth
AS $$
DECLARE v_actor uuid:=auth.uid(); v_role text;
BEGIN
 v_role:=public.assert_credit_actor_v1(v_actor,'SHORT_TERM');
 IF v_actor IS NULL OR v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','FINANCE_EXEC','ADMIN','SUPER_ADMIN','OWNER') THEN
   RAISE EXCEPTION 'WALLET_WITHDRAWAL_FINANCE_REQUIRED' USING ERRCODE='42501';
 END IF;
 RETURN QUERY SELECT w.id,w.amount_minor,w.status,w.requested_at,w.destination_reference
 FROM public.wallet_withdrawal_requests w WHERE w.company_id=p_company_id ORDER BY w.requested_at DESC,w.id LIMIT 100;
END;
$$;
REVOKE ALL ON FUNCTION public.list_wallet_withdrawals_finance_v1(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.list_wallet_withdrawals_finance_v1(uuid) TO authenticated;
