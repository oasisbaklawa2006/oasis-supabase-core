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
  PERFORM pg_advisory_xact_lock(hashtextextended('oa-fin-policy:'||p_company_id::text,0));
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
  status text NOT NULL DEFAULT 'requested' CHECK(status IN ('requested','rejected','reserved','payout_pending','paid','payout_failed','cancelled')),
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
  CHECK ((status IN ('payout_failed','cancelled')) = (release_entry_id IS NOT NULL))
);
ALTER TABLE public.wallet_withdrawal_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.wallet_withdrawal_requests FROM PUBLIC, anon, authenticated, service_role;

CREATE TABLE public.wallet_withdrawal_events (
  request_id uuid NOT NULL REFERENCES public.wallet_withdrawal_requests(id),
  event_key text NOT NULL CHECK(event_key ~ '^[A-Za-z0-9._-]{16,128}$'),
  action text NOT NULL CHECK(action IN ('reserve','reject','authorize_payout','confirm_paid','confirm_failed','cancel')),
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


-- Checkout rollout is intentionally disabled until enabled-path integration,
-- concurrency, app compatibility and independent release certification pass.
-- No application role can enable it.
CREATE TABLE public.finance_commercial_policy_rollout (
  singleton boolean PRIMARY KEY DEFAULT true CHECK(singleton),
  enabled boolean NOT NULL DEFAULT false
);
INSERT INTO public.finance_commercial_policy_rollout(singleton,enabled) VALUES(true,false);
ALTER TABLE public.finance_commercial_policy_rollout ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.finance_commercial_policy_rollout FROM PUBLIC,anon,authenticated,service_role;

CREATE TABLE public.order_payment_policy_snapshots (
  order_id uuid PRIMARY KEY REFERENCES public.orders(id),
  company_id uuid NOT NULL REFERENCES public.companies(id),
  policy_terms jsonb NOT NULL CHECK(jsonb_typeof(policy_terms)='object'),
  accepted_at timestamptz NOT NULL,
  transfer_expires_at timestamptz NOT NULL,
  CHECK(transfer_expires_at=accepted_at+interval '24 hours')
);
ALTER TABLE public.order_payment_policy_snapshots ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.order_payment_policy_snapshots FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER order_payment_policy_snapshot_immutable BEFORE UPDATE OR DELETE ON public.order_payment_policy_snapshots
 FOR EACH ROW EXECUTE FUNCTION public.prevent_company_commercial_policy_rewrite_v1();

-- Only canonical quote and checkout writers call this helper. It serializes
-- policy publication with quote validation and submission in the same xact.
-- Historical and non-INR flows are not silently repriced.
CREATE FUNCTION public.resolve_checkout_payment_policy_internal_v1(p_company_id uuid,p_total numeric,p_lines jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,public
AS $$
DECLARE v_policy public.company_commercial_policies%ROWTYPE; v_tier text; v_minor bigint; v_advance bigint;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.finance_commercial_policy_rollout WHERE singleton AND enabled) THEN RETURN NULL; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(p_lines) x(line) WHERE x.line->>'currency' IS DISTINCT FROM 'INR') THEN RETURN NULL; END IF;
 IF p_company_id IS NULL OR p_total IS NULL OR p_total<=0 OR p_total<>round(p_total,2) THEN
   RAISE EXCEPTION 'COMMERCIAL_POLICY_AMOUNT_INVALID' USING ERRCODE='22023';
 END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('oa-fin-policy:'||p_company_id::text,0));
 SELECT * INTO v_policy FROM public.company_commercial_policies
  WHERE company_id=p_company_id ORDER BY version DESC LIMIT 1;
 v_tier:=coalesce(v_policy.advance_tier,'general');
 v_minor:=(p_total*100)::bigint;
 v_advance:=public.calculate_company_advance_minor_v1(v_minor,v_tier);
 IF v_advance>v_minor THEN RAISE EXCEPTION 'COMMERCIAL_POLICY_SMALL_ORDER_EXCEPTION_REQUIRED' USING ERRCODE='22023'; END IF;
 RETURN jsonb_build_object('contract','OA-FIN-PAY-002','company_id',p_company_id,
  'version',coalesce(v_policy.version,0),'advance_tier',v_tier,
  'production_without_advance',coalesce(v_policy.production_without_advance,false),
  'order_value_minor',v_minor,'advance_required_minor',v_advance,'transfer_window_seconds',86400);
END;
$$;
REVOKE ALL ON FUNCTION public.resolve_checkout_payment_policy_internal_v1(uuid,numeric,jsonb) FROM PUBLIC,anon,authenticated,service_role;

create or replace function public.customer_checkout_quote_v1()
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, auth, extensions
as $$
declare
  v_uid uuid := auth.uid(); v_company_id uuid; v_draft public.customer_order_drafts%rowtype;
  v_line record; v_auth record; v_snapshot jsonb := '[]'::jsonb; v_total numeric := 0; v_advance numeric; v_quote jsonb;
  v_fingerprint text; v_expires timestamptz; v_policy jsonb;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
  v_company_id := public.customer_buyer_eligible_company_id();
  if v_company_id is null then raise exception 'BUYER_NOT_ELIGIBLE' using errcode = '42501'; end if;
  select * into v_draft from public.customer_order_drafts d where d.company_id = v_company_id and d.status = 'active'
  order by d.updated_at desc, d.created_at desc, d.id limit 1;
  if not found then raise exception 'DRAFT_NOT_FOUND' using errcode = 'P0002'; end if;
  if public.customer_draft_last_activity_v1(v_draft.id) < statement_timestamp() - public.customer_draft_ttl_v1() then
    raise exception 'DRAFT_EXPIRED' using errcode = '22023';
  end if;
  if v_draft.readiness_status is distinct from 'ready' then raise exception 'DRAFT_NOT_READY' using errcode = '22023'; end if;
  for v_line in select l.* from public.customer_order_draft_lines l where l.draft_id = v_draft.id order by l.product_id, l.id loop
    select * into v_auth from public.customer_resolve_buyer_product_authority_v1(v_company_id, v_line.product_id);
    if not coalesce(v_auth.is_available, false) then raise exception 'PRODUCT_UNAVAILABLE' using errcode = '22023'; end if;
    if not public.customer_validate_order_quantity_v1(v_line.quantity, v_auth.minimum_order_quantity, v_auth.order_increment, v_auth.min_carton_qty)
    then raise exception 'QUANTITY_RULE_VIOLATION' using errcode = '22023'; end if;
    if v_line.quantity is null or v_line.quantity <= 0 or v_auth.selling_price is null or v_auth.selling_price <= 0
       or nullif(btrim(v_auth.currency), '') is null or nullif(btrim(v_auth.uom), '') is null
       or v_auth.gst_rate is null or v_auth.gst_rate < 0 or v_auth.gst_rate > 100 or v_auth.tax_inclusive is null
       or nullif(btrim(v_auth.sku), '') is null or nullif(btrim(v_auth.product_name), '') is null
    then raise exception 'CHECKOUT_COMMERCIAL_AUTHORITY_INCOMPLETE' using errcode = '22023'; end if;
    v_snapshot := v_snapshot || jsonb_build_array(jsonb_build_object(
      'product_id', v_line.product_id, 'quantity', v_line.quantity, 'selling_price', v_auth.selling_price, 'currency', v_auth.currency,
      'uom', v_auth.uom, 'gst_rate', v_auth.gst_rate, 'tax_inclusive', v_auth.tax_inclusive, 'sku', v_auth.sku, 'product_name', v_auth.product_name,
      'minimum_order_quantity', v_auth.minimum_order_quantity, 'order_increment', v_auth.order_increment, 'min_carton_qty', v_auth.min_carton_qty));
    v_total := v_total + (v_line.quantity * v_auth.selling_price *
      case when v_auth.tax_inclusive then 1::numeric else 1::numeric + (v_auth.gst_rate / 100::numeric) end);
  end loop;
  if jsonb_array_length(v_snapshot) = 0 then raise exception 'CHECKOUT_SNAPSHOT_INVALID' using errcode = '22023'; end if;
  v_total := round(v_total, 2);
  if v_total <= 0 then raise exception 'CHECKOUT_TOTAL_INVALID' using errcode = '22023'; end if;
  v_policy := public.resolve_checkout_payment_policy_internal_v1(v_company_id,v_total,v_snapshot);
  v_advance := CASE WHEN v_policy IS NULL THEN public.calculate_sales_order_advance_v1(v_total)
    ELSE (v_policy->>'advance_required_minor')::numeric/100 END;
  if v_advance < 0 OR (v_advance = 0 AND (v_policy->>'advance_tier') IS DISTINCT FROM 'zero')
    then raise exception 'CHECKOUT_ADVANCE_INVALID' using errcode = '22023'; end if;
  v_quote := jsonb_build_object('draft_id', v_draft.id, 'lines', v_snapshot, 'sales_order_value', v_total, 'advance_required', v_advance);
  IF v_policy IS NOT NULL THEN v_quote:=v_quote||jsonb_build_object('payment_policy',v_policy); END IF;
  v_fingerprint := md5(v_quote::text);

  insert into public.customer_checkout_quote_issues as qi (company_id, draft_id, fingerprint, issued_at, expires_at)
  values (v_company_id, v_draft.id, v_fingerprint, statement_timestamp(), statement_timestamp() + public.customer_checkout_quote_ttl_v1())
  on conflict (company_id, draft_id, fingerprint) do update
    set issued_at = excluded.issued_at, expires_at = excluded.expires_at
    where qi.expires_at <= statement_timestamp()
  returning qi.expires_at into v_expires;
  if v_expires is null then
    select qi.expires_at into v_expires from public.customer_checkout_quote_issues qi
     where qi.company_id = v_company_id and qi.draft_id = v_draft.id and qi.fingerprint = v_fingerprint;
  end if;

  return v_quote || jsonb_build_object('fingerprint', v_fingerprint, 'expires_at', v_expires);
end;
$$;

CREATE OR REPLACE FUNCTION public.submit_customer_order_v1(p_idempotency_key text,p_requested_dispatch_date date DEFAULT NULL)
RETURNS TABLE(order_id uuid,order_number text,sales_order_value numeric,advance_required numeric,draft_id uuid,is_duplicate_submission boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public,auth,extensions AS $$
#variable_conflict use_column
DECLARE
 v_uid uuid:=auth.uid(); v_company_id uuid; v_draft public.customer_order_drafts%rowtype;
 v_existing_order_id uuid; v_existing_order_number text; v_existing_so_value numeric; v_existing_advance numeric; v_promoted_draft_id uuid;
 v_order_id uuid; v_order_number text; v_snapshot jsonb:='[]'::jsonb; v_total numeric:=0; v_advance numeric; v_line record; v_auth record; v_policy jsonb; v_accepted_at timestamptz;
BEGIN
 IF v_uid IS NULL THEN RAISE EXCEPTION 'AUTH_REQUIRED: authentication is required' USING ERRCODE='28000'; END IF;
 IF coalesce(btrim(p_idempotency_key),'')='' THEN RAISE EXCEPTION 'VALIDATION_FAILED: idempotency_key is required'; END IF;
 v_company_id:=public.customer_buyer_eligible_company_id();
 IF v_company_id IS NULL THEN RAISE EXCEPTION 'BUYER_NOT_ELIGIBLE: approved buyer company context is required' USING ERRCODE='42501'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('customer_checkout:'||v_company_id::text||':'||btrim(p_idempotency_key),0));
 SELECT o.id,o.order_number,o.sales_order_value,o.advance_required INTO v_existing_order_id,v_existing_order_number,v_existing_so_value,v_existing_advance
 FROM public.orders o WHERE o.company_id=v_company_id AND o.order_origin='CUSTOMER_APP' AND o.checkout_idempotency_key=btrim(p_idempotency_key) LIMIT 1;
 IF v_existing_order_id IS NOT NULL THEN
   SELECT d.id INTO v_promoted_draft_id FROM public.customer_order_drafts d WHERE d.promoted_order_id=v_existing_order_id LIMIT 1;
   RETURN QUERY SELECT v_existing_order_id,v_existing_order_number,v_existing_so_value,v_existing_advance,v_promoted_draft_id,true; RETURN;
 END IF;
 SELECT * INTO v_draft FROM public.customer_order_drafts d WHERE d.company_id=v_company_id AND d.status='active'
 ORDER BY d.updated_at DESC,d.created_at DESC,d.id LIMIT 1 FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'DRAFT_NOT_FOUND: no active customer order draft exists for checkout' USING ERRCODE='P0002'; END IF;
 PERFORM public.customer_order_draft_audit_v1(v_draft.id,v_company_id,v_uid,'SUBMIT_ATTEMPT',jsonb_build_object('idempotency_key',btrim(p_idempotency_key)));
 PERFORM public.customer_recompute_draft_readiness_v1(v_draft.id);
 SELECT * INTO v_draft FROM public.customer_order_drafts WHERE id=v_draft.id;
 IF v_draft.readiness_status<>'ready' THEN RAISE EXCEPTION 'DRAFT_NOT_READY: draft cannot be submitted (issues: %)',v_draft.readiness_issues::text; END IF;
 FOR v_line IN SELECT l.* FROM public.customer_order_draft_lines l WHERE l.draft_id=v_draft.id LOOP
   SELECT * INTO v_auth FROM public.customer_resolve_buyer_product_authority_v1(v_company_id,v_line.product_id);
   IF NOT coalesce(v_auth.is_available,false) THEN RAISE EXCEPTION 'PRODUCT_UNAVAILABLE: product % is not available at checkout',v_line.product_id; END IF;
   IF NOT public.customer_validate_order_quantity_v1(v_line.quantity,v_auth.minimum_order_quantity,v_auth.order_increment,v_auth.min_carton_qty) THEN
     RAISE EXCEPTION 'QUANTITY_RULE_VIOLATION: product % failed MOQ/increment/carton validation at checkout',v_line.product_id;
   END IF;
   IF v_line.quantity IS NULL OR v_line.quantity<=0 OR v_auth.selling_price IS NULL OR v_auth.selling_price<=0
      OR nullif(btrim(v_auth.currency),'') IS NULL OR nullif(btrim(v_auth.uom),'') IS NULL
      OR v_auth.gst_rate IS NULL OR v_auth.gst_rate<0 OR v_auth.gst_rate>100 OR v_auth.tax_inclusive IS NULL
      OR nullif(btrim(v_auth.sku),'') IS NULL OR nullif(btrim(v_auth.product_name),'') IS NULL THEN
     RAISE EXCEPTION 'CHECKOUT_COMMERCIAL_AUTHORITY_INCOMPLETE: product % has incomplete pricing/tax/UOM authority',v_line.product_id USING ERRCODE='22023';
   END IF;
   v_snapshot:=v_snapshot||jsonb_build_array(jsonb_build_object(
     'product_id',v_line.product_id,'quantity',v_line.quantity,'selling_price',v_auth.selling_price,'currency',v_auth.currency,
     'uom',v_auth.uom,'gst_rate',v_auth.gst_rate,'tax_inclusive',v_auth.tax_inclusive,'sku',v_auth.sku,'product_name',v_auth.product_name,
     'minimum_order_quantity',v_auth.minimum_order_quantity,'order_increment',v_auth.order_increment,'min_carton_qty',v_auth.min_carton_qty));
   v_total:=v_total+(v_line.quantity*v_auth.selling_price*
     CASE WHEN v_auth.tax_inclusive THEN 1::numeric ELSE 1::numeric+(v_auth.gst_rate/100::numeric) END);
 END LOOP;
 IF jsonb_array_length(v_snapshot)=0 THEN RAISE EXCEPTION 'CHECKOUT_SNAPSHOT_INVALID: no checkout lines captured' USING ERRCODE='22023'; END IF;
 v_total:=round(v_total,2);
 IF v_total<=0 THEN RAISE EXCEPTION 'CHECKOUT_TOTAL_INVALID: Sales Order value must be positive' USING ERRCODE='22023'; END IF;
 v_policy:=public.resolve_checkout_payment_policy_internal_v1(v_company_id,v_total,v_snapshot);
 v_advance:=CASE WHEN v_policy IS NULL THEN public.calculate_sales_order_advance_v1(v_total)
   ELSE (v_policy->>'advance_required_minor')::numeric/100 END;
 IF v_advance<0 OR (v_advance=0 AND (v_policy->>'advance_tier') IS DISTINCT FROM 'zero')
 THEN RAISE EXCEPTION 'CHECKOUT_ADVANCE_INVALID' USING ERRCODE='22023'; END IF;
 PERFORM set_config('app.sales_order_authority','CUSTOMER_CHECKOUT',true);
 INSERT INTO public.sales_order_creation_scopes(backend_pid,transaction_id,authority) VALUES(pg_backend_pid(),txid_current(),'CUSTOMER_CHECKOUT')
 ON CONFLICT(backend_pid,transaction_id) DO UPDATE SET authority=EXCLUDED.authority,created_at=statement_timestamp();
 INSERT INTO public.orders(company_id,status,order_origin,checkout_idempotency_key,checkout_snapshot,requested_dispatch_date,tracking_token,sales_order_value,advance_required)
 VALUES(v_company_id,'submitted','CUSTOMER_APP',btrim(p_idempotency_key),v_snapshot,p_requested_dispatch_date,encode(extensions.gen_random_bytes(16),'hex'),v_total,v_advance)
 RETURNING id,orders.order_number INTO v_order_id,v_order_number;
 IF v_policy IS NOT NULL THEN
   v_accepted_at:=clock_timestamp();
   INSERT INTO public.order_payment_policy_snapshots(order_id,company_id,policy_terms,accepted_at,transfer_expires_at)
   VALUES(v_order_id,v_company_id,v_policy,v_accepted_at,public.accepted_order_transfer_expires_at_v1(v_accepted_at));
 END IF;
 DELETE FROM public.sales_order_creation_scopes WHERE backend_pid=pg_backend_pid() AND transaction_id=txid_current();
 FOR v_line IN SELECT l.* FROM public.customer_order_draft_lines l WHERE l.draft_id=v_draft.id LOOP
   INSERT INTO public.order_items(order_id,product_id,quantity,pack_size) VALUES(v_order_id,v_line.product_id,v_line.quantity,v_line.uom_snapshot);
 END LOOP;
 UPDATE public.customer_order_drafts SET status='promoted',promoted_order_id=v_order_id,updated_at=now() WHERE id=v_draft.id;
 PERFORM public.customer_order_draft_audit_v1(v_draft.id,v_company_id,v_uid,'PROMOTE',jsonb_build_object('order_id',v_order_id,'idempotency_key',btrim(p_idempotency_key)));
 RETURN QUERY SELECT v_order_id,v_order_number,o.sales_order_value,o.advance_required,v_draft.id,false FROM public.orders o WHERE o.id=v_order_id;
EXCEPTION WHEN unique_violation THEN
 SELECT o.id,o.order_number,o.sales_order_value,o.advance_required INTO v_existing_order_id,v_existing_order_number,v_existing_so_value,v_existing_advance
 FROM public.orders o WHERE o.company_id=v_company_id AND o.order_origin='CUSTOMER_APP' AND o.checkout_idempotency_key=btrim(p_idempotency_key) LIMIT 1;
 IF v_existing_order_id IS NULL THEN RAISE; END IF;
 SELECT d.id INTO v_promoted_draft_id FROM public.customer_order_drafts d WHERE d.promoted_order_id=v_existing_order_id LIMIT 1;
 RETURN QUERY SELECT v_existing_order_id,v_existing_order_number,v_existing_so_value,v_existing_advance,v_promoted_draft_id,true;
END $$;

CREATE OR REPLACE FUNCTION public.submit_customer_order_quoted_v1(p_idempotency_key text, p_quote_fingerprint text, p_requested_dispatch_date date DEFAULT NULL::date)
 RETURNS TABLE(order_id uuid, order_number text, sales_order_value numeric, advance_required numeric, draft_id uuid, is_duplicate_submission boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'auth', 'extensions'
AS $function$
DECLARE v_company_id uuid; v_draft_id uuid; v_quote jsonb; v_result record; v_final_lines jsonb; v_expires timestamptz; v_frozen_policy jsonb;
BEGIN
 IF auth.uid() IS NULL THEN RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE='28000'; END IF;
 IF p_quote_fingerprint IS NULL OR p_quote_fingerprint !~ '^[0-9a-f]{32}$' THEN RAISE EXCEPTION 'QUOTE_APPROVAL_REQUIRED' USING ERRCODE='22023'; END IF;
 v_company_id:=public.customer_buyer_eligible_company_id();
 IF v_company_id IS NULL THEN RAISE EXCEPTION 'COMPANY_ACCESS_REQUIRED' USING ERRCODE='42501'; END IF;
 IF coalesce(btrim(p_idempotency_key),'')='' THEN RAISE EXCEPTION 'VALIDATION_FAILED' USING ERRCODE='22023'; END IF;
 -- Same advisory lock, same order (advisory then draft row) as the canonical writer: no lock-order inversion.
 PERFORM pg_advisory_xact_lock(hashtextextended('customer_checkout:'||v_company_id::text||':'||btrim(p_idempotency_key),0));
 -- Replay is allowed only for the SAME approved commercial quote.
 -- Reconstruct its fingerprint from the immutable order snapshot and promoted draft.
 -- Never use live catalogue prices for replay: they may have changed since approval.
 IF EXISTS (SELECT 1 FROM public.orders o WHERE o.company_id=v_company_id AND o.order_origin='CUSTOMER_APP'
            AND o.checkout_idempotency_key=btrim(p_idempotency_key)) THEN
   SELECT jsonb_build_object('draft_id',d.id,
     -- The quote sorts lines by product UUID; the canonical writer stores them in unspecified scan order.
     -- Normalize the immutable stored snapshot before reconstructing the original fingerprint.
     'lines',(SELECT coalesce(jsonb_agg(s.line ORDER BY (s.line->>'product_id')::uuid),'[]'::jsonb)
              FROM jsonb_array_elements(o.checkout_snapshot) AS s(line)),
     'sales_order_value',o.sales_order_value,'advance_required',o.advance_required)
   INTO v_quote FROM public.orders o
   JOIN public.customer_order_drafts d ON d.promoted_order_id=o.id AND d.company_id=v_company_id
   WHERE o.company_id=v_company_id AND o.order_origin='CUSTOMER_APP'
     AND o.checkout_idempotency_key=btrim(p_idempotency_key);
   SELECT s.policy_terms INTO v_frozen_policy FROM public.order_payment_policy_snapshots s
     JOIN public.orders o ON o.id=s.order_id AND o.company_id=s.company_id
     WHERE o.company_id=v_company_id AND o.order_origin='CUSTOMER_APP' AND o.checkout_idempotency_key=btrim(p_idempotency_key);
   IF v_frozen_policy IS NOT NULL THEN v_quote:=v_quote||jsonb_build_object('payment_policy',v_frozen_policy); END IF;
   IF v_quote IS NULL OR md5(v_quote::text) IS DISTINCT FROM p_quote_fingerprint
   THEN RAISE EXCEPTION 'QUOTE_CHANGED_REFRESH_REQUIRED' USING ERRCODE='22023'; END IF;
   RETURN QUERY SELECT * FROM public.submit_customer_order_v1(p_idempotency_key,p_requested_dispatch_date);
   RETURN;
 END IF;
 IF p_requested_dispatch_date IS NOT NULL AND p_requested_dispatch_date < current_date
 THEN RAISE EXCEPTION 'DISPATCH_DATE_IN_PAST' USING ERRCODE='22023'; END IF;
 SELECT d.id INTO v_draft_id FROM public.customer_order_drafts d WHERE d.company_id=v_company_id AND d.status='active'
 ORDER BY d.updated_at DESC,d.created_at DESC,d.id LIMIT 1 FOR UPDATE;
 IF v_draft_id IS NULL THEN RAISE EXCEPTION 'DRAFT_NOT_FOUND' USING ERRCODE='P0002'; END IF;
 IF public.customer_draft_last_activity_v1(v_draft_id) < statement_timestamp() - public.customer_draft_ttl_v1()
 THEN RAISE EXCEPTION 'DRAFT_EXPIRED' USING ERRCODE='22023'; END IF;
 SELECT qi.expires_at INTO v_expires FROM public.customer_checkout_quote_issues qi
  WHERE qi.company_id=v_company_id AND qi.draft_id=v_draft_id AND qi.fingerprint=p_quote_fingerprint;
 IF v_expires IS NULL THEN RAISE EXCEPTION 'QUOTE_CHANGED_REFRESH_REQUIRED' USING ERRCODE='22023'; END IF;
 IF v_expires <= statement_timestamp() THEN RAISE EXCEPTION 'QUOTE_EXPIRED' USING ERRCODE='22023'; END IF;
 PERFORM public.customer_recompute_draft_readiness_v1(v_draft_id);
 IF NOT EXISTS (SELECT 1 FROM public.customer_order_drafts d WHERE d.id=v_draft_id AND d.status='active' AND d.readiness_status='ready')
 THEN RAISE EXCEPTION 'DRAFT_NOT_READY' USING ERRCODE='22023'; END IF;
 v_quote:=public.customer_checkout_quote_v1();
 IF v_quote->>'draft_id' IS DISTINCT FROM v_draft_id::text OR v_quote->>'fingerprint' IS DISTINCT FROM p_quote_fingerprint
 THEN RAISE EXCEPTION 'QUOTE_CHANGED_REFRESH_REQUIRED' USING ERRCODE='22023'; END IF;
 SELECT * INTO v_result FROM public.submit_customer_order_v1(p_idempotency_key,p_requested_dispatch_date);
 -- The canonical writer re-resolves prices and taxes after the quote check. Validate the
 -- ENTIRE persisted immutable commercial snapshot: offsetting price changes can leave totals equal.
 -- Any mismatch raises an exception and rolls back the order, items, and draft promotion.
 IF v_result.order_id IS NULL OR v_result.draft_id IS DISTINCT FROM v_draft_id
    OR v_result.is_duplicate_submission IS DISTINCT FROM false
 THEN RAISE EXCEPTION 'QUOTE_CHANGED_REFRESH_REQUIRED' USING ERRCODE='22023'; END IF;
 SELECT coalesce(jsonb_agg(s.line ORDER BY (s.line->>'product_id')::uuid),'[]'::jsonb)
   INTO v_final_lines
   FROM public.orders o
   CROSS JOIN LATERAL jsonb_array_elements(o.checkout_snapshot) AS s(line)
   WHERE o.id=v_result.order_id AND o.company_id=v_company_id AND o.order_origin='CUSTOMER_APP';
 SELECT s.policy_terms INTO v_frozen_policy FROM public.order_payment_policy_snapshots s WHERE s.order_id=v_result.order_id AND s.company_id=v_company_id;
 IF v_frozen_policy IS DISTINCT FROM (v_quote->'payment_policy')
    OR v_final_lines IS DISTINCT FROM (v_quote->'lines')
    OR v_result.sales_order_value IS DISTINCT FROM (v_quote->>'sales_order_value')::numeric
    OR v_result.advance_required IS DISTINCT FROM (v_quote->>'advance_required')::numeric
 THEN RAISE EXCEPTION 'QUOTE_CHANGED_REFRESH_REQUIRED' USING ERRCODE='22023'; END IF;
 RETURN QUERY SELECT v_result.order_id,v_result.order_number,v_result.sales_order_value,
   v_result.advance_required,v_result.draft_id,v_result.is_duplicate_submission;
END $function$;

CREATE OR REPLACE FUNCTION public.build_sales_order_commercial_snapshot_v1(p_order_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE
 v_order public.orders%rowtype; v_company public.companies%rowtype; v_lines jsonb:='[]'::jsonb; v_unavailable_product uuid;
 v_source_reference text; v_source_draft_id uuid; v_expected_advance numeric; v_snapshot_total numeric; v_terms jsonb; v_payment_snapshot public.order_payment_policy_snapshots%ROWTYPE;
BEGIN
 SELECT * INTO v_order FROM public.orders WHERE id=p_order_id FOR SHARE;
 IF NOT FOUND THEN RAISE EXCEPTION 'ORDER_NOT_FOUND' USING ERRCODE='P0001'; END IF;
 SELECT * INTO v_company FROM public.companies WHERE id=v_order.company_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'ORDER_COMPANY_REQUIRED' USING ERRCODE='P0001'; END IF;
 IF v_order.order_origin='CUSTOMER_APP' THEN
   v_snapshot_total:=public.customer_checkout_snapshot_total_v1(p_order_id);
   IF v_order.sales_order_value IS DISTINCT FROM v_snapshot_total THEN
     RAISE EXCEPTION 'CHECKOUT_ORDER_TOTAL_MISMATCH: stored %, snapshot %',v_order.sales_order_value,v_snapshot_total USING ERRCODE='P0001';
   END IF;
   SELECT * INTO v_payment_snapshot FROM public.order_payment_policy_snapshots WHERE order_id=p_order_id AND company_id=v_order.company_id;
   IF FOUND THEN
     v_terms:=v_payment_snapshot.policy_terms;
     IF (v_terms->>'order_value_minor')::numeric/100 IS DISTINCT FROM v_snapshot_total THEN
       RAISE EXCEPTION 'COMMERCIAL_POLICY_SNAPSHOT_TOTAL_MISMATCH' USING ERRCODE='40001';
     END IF;
     v_expected_advance:=(v_terms->>'advance_required_minor')::numeric/100;
   ELSE
     v_expected_advance:=public.calculate_sales_order_advance_v1(v_snapshot_total);
   END IF;
   IF v_order.advance_required IS DISTINCT FROM v_expected_advance THEN
     RAISE EXCEPTION 'GOVERNED_ADVANCE_STALE: stored %, expected % for checkout value %',v_order.advance_required,v_expected_advance,v_snapshot_total USING ERRCODE='P0001';
   END IF;
   SELECT coalesce(jsonb_agg(jsonb_build_object(
     'order_item_id',q.id,'product_id',q.product_id,'sku',q.sku,'product_name',q.product_name,'quantity',q.quantity,
     'uom',q.uom,'pack_size',q.uom,'carton_type',q.carton_type,'unit_price',q.selling_price,'discount_amount',0,
     'taxable_value',round(q.taxable_value,2),'tax_amount',round(q.line_total-q.taxable_value,2),'currency',q.currency,
     'gst_rate',q.gst_rate,'tax_inclusive',q.tax_inclusive,'line_total',round(q.line_total,2)) ORDER BY q.id),'[]'::jsonb) INTO v_lines
   FROM (
     SELECT oi.id,oi.product_id,oi.carton_type,s.line->>'sku' sku,s.line->>'product_name' product_name,
       (s.line->>'quantity')::numeric quantity,s.line->>'uom' uom,(s.line->>'selling_price')::numeric selling_price,
       s.line->>'currency' currency,(s.line->>'gst_rate')::numeric gst_rate,(s.line->>'tax_inclusive')::boolean tax_inclusive,
       CASE WHEN (s.line->>'tax_inclusive')::boolean AND (s.line->>'gst_rate')::numeric>0
         THEN (s.line->>'quantity')::numeric*(s.line->>'selling_price')::numeric/(1+(s.line->>'gst_rate')::numeric/100)
         ELSE (s.line->>'quantity')::numeric*(s.line->>'selling_price')::numeric END taxable_value,
       (s.line->>'quantity')::numeric*(s.line->>'selling_price')::numeric*
       CASE WHEN (s.line->>'tax_inclusive')::boolean THEN 1 ELSE 1+(s.line->>'gst_rate')::numeric/100 END line_total
     FROM public.order_items oi JOIN LATERAL
       (SELECT x.line FROM jsonb_array_elements(v_order.checkout_snapshot) x(line) WHERE (x.line->>'product_id')::uuid=oi.product_id) s ON true
     WHERE oi.order_id=p_order_id
   ) q;
 ELSE
   v_expected_advance:=public.calculate_sales_order_advance_v1(v_order.sales_order_value);
   IF v_order.advance_required IS DISTINCT FROM v_expected_advance THEN
     RAISE EXCEPTION 'GOVERNED_ADVANCE_STALE: stored %, expected % for sales order value %',v_order.advance_required,v_expected_advance,v_order.sales_order_value USING ERRCODE='P0001';
   END IF;
   SELECT oi.product_id INTO v_unavailable_product FROM public.order_items oi LEFT JOIN LATERAL
     public.customer_resolve_buyer_product_authority_v1(v_order.company_id,oi.product_id) a ON true
     WHERE oi.order_id=p_order_id AND NOT coalesce(a.is_available,false) ORDER BY oi.id LIMIT 1;
   IF v_unavailable_product IS NOT NULL THEN RAISE EXCEPTION 'PRODUCT_UNAVAILABLE' USING ERRCODE='P0001'; END IF;
   SELECT coalesce(jsonb_agg(jsonb_build_object(
     'order_item_id',q.id,'product_id',q.product_id,'sku',q.sku,'product_name',q.product_name,'quantity',q.quantity,
     'uom',coalesce(q.pack_size,q.uom),'pack_size',q.pack_size,'carton_type',q.carton_type,'unit_price',q.selling_price,
     'discount_amount',0,'taxable_value',round(q.taxable_value,2),'tax_amount',round(q.line_total-q.taxable_value,2),
     'currency',q.currency,'gst_rate',q.gst_rate,'tax_inclusive',q.tax_inclusive,'line_total',round(q.line_total,2)) ORDER BY q.id),'[]'::jsonb) INTO v_lines
   FROM (
     SELECT oi.id,oi.product_id,oi.quantity,oi.pack_size,oi.carton_type,p.sku,p.product_name,a.uom,a.selling_price,a.currency,
       coalesce(a.gst_rate,0) gst_rate,coalesce(a.tax_inclusive,false) tax_inclusive,
       CASE WHEN coalesce(a.tax_inclusive,false) AND coalesce(a.gst_rate,0)>0
         THEN coalesce(oi.quantity,0)*coalesce(a.selling_price,0)/(1+a.gst_rate/100)
         ELSE coalesce(oi.quantity,0)*coalesce(a.selling_price,0) END taxable_value,
       coalesce(oi.quantity,0)*coalesce(a.selling_price,0)*
       CASE WHEN coalesce(a.tax_inclusive,false) THEN 1 ELSE 1+coalesce(a.gst_rate,0)/100 END line_total
     FROM public.order_items oi JOIN public.products p ON p.id=oi.product_id LEFT JOIN LATERAL
       public.customer_resolve_buyer_product_authority_v1(v_order.company_id,oi.product_id) a ON true WHERE oi.order_id=p_order_id
   ) q;
 END IF;
 IF jsonb_array_length(v_lines)=0 THEN RAISE EXCEPTION 'ORDER_HAS_NO_COMMERCIAL_LINES' USING ERRCODE='P0001'; END IF;
 IF v_order.order_origin='WHATSAPP' THEN
   SELECT source_reference INTO v_source_reference FROM public.sales_order_commercial_versions WHERE order_id=p_order_id ORDER BY version_number DESC LIMIT 1;
   IF v_source_reference IS NULL THEN
     SELECT d.id INTO v_source_draft_id FROM public.sales_order_drafts d WHERE d.promoted_order_id=p_order_id ORDER BY d.id LIMIT 1;
     IF NOT FOUND THEN RAISE EXCEPTION 'WHATSAPP_SOURCE_REFERENCE_REQUIRED' USING ERRCODE='P0001'; END IF;
     IF EXISTS(SELECT 1 FROM public.sales_order_drafts d WHERE d.promoted_order_id=p_order_id AND d.id<>v_source_draft_id) THEN
       RAISE EXCEPTION 'WHATSAPP_SOURCE_REFERENCE_AMBIGUOUS' USING ERRCODE='P0001';
     END IF;
     v_source_reference:='wa-draft:'||v_source_draft_id::text;
   END IF;
 ELSE v_source_reference:=coalesce(v_order.checkout_idempotency_key,v_order.order_number); END IF;
 RETURN jsonb_build_object('order_id',v_order.id,'order_number',v_order.order_number,'source_channel',v_order.order_origin,
   'source_reference',v_source_reference,'company_id',v_company.id,'company_name',v_company.business_name,'branch_reference',null,
   'contact_reference',null,'payment_terms',v_company.payment_terms,'requested_dispatch_date',v_order.requested_dispatch_date,
   'lines',v_lines,'packing_charge',0,'other_approved_charges',0,'discount_total',0,'sales_order_value',v_order.sales_order_value,
   'advance_required',v_order.advance_required,'advance_rule_version',
   CASE WHEN v_terms IS NULL THEN 'advance-30pct-nearest-inr-500/v2' ELSE 'OA-FIN-PAY-002' END)
   || CASE WHEN v_terms IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('payment_policy',v_terms,
      'payment_accepted_at',v_payment_snapshot.accepted_at,'transfer_expires_at',v_payment_snapshot.transfer_expires_at) END;
END $$;

CREATE OR REPLACE FUNCTION public.create_sales_order_commercial_version_v1(
  p_order_id uuid, p_change_reason text, p_correlation_id text, p_idempotency_key text, p_actor_id uuid DEFAULT auth.uid()
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE v_existing uuid; v_order public.orders%rowtype; v_snapshot jsonb; v_version int; v_id uuid;
BEGIN
  IF nullif(btrim(p_change_reason), '') IS NULL OR nullif(btrim(p_correlation_id), '') IS NULL OR nullif(btrim(p_idempotency_key), '') IS NULL THEN
    RAISE EXCEPTION 'COMMERCIAL_VERSION_EVIDENCE_REQUIRED' USING ERRCODE = 'P0001';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('so-commercial-version:' || p_order_id::text, 0));
  SELECT id INTO v_existing FROM public.sales_order_commercial_versions
   WHERE idempotency_key = p_idempotency_key AND order_id = p_order_id;
  IF v_existing IS NOT NULL THEN RETURN v_existing; END IF;
  IF EXISTS (SELECT 1 FROM public.sales_order_commercial_versions WHERE idempotency_key = p_idempotency_key) THEN
    RAISE EXCEPTION 'COMMERCIAL_VERSION_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505';
  END IF;
  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'ORDER_NOT_FOUND' USING ERRCODE = 'P0001'; END IF;
  v_snapshot := public.build_sales_order_commercial_snapshot_v1(p_order_id);
  SELECT coalesce(max(version_number), 0) + 1 INTO v_version FROM public.sales_order_commercial_versions WHERE order_id = p_order_id;
  INSERT INTO public.sales_order_commercial_versions(order_id, version_number, supersedes_version_id, source_channel, source_reference,
    commercial_snapshot, previous_commercial_snapshot, snapshot_fingerprint, sales_order_value, advance_required, advance_rule_version, change_reason, correlation_id, idempotency_key, created_by)
  VALUES (p_order_id, v_version, (SELECT id FROM public.sales_order_commercial_versions WHERE order_id=p_order_id ORDER BY version_number DESC LIMIT 1),
    v_order.order_origin, v_snapshot->>'source_reference', v_snapshot,
    (SELECT commercial_snapshot FROM public.sales_order_commercial_versions WHERE order_id=p_order_id ORDER BY version_number DESC LIMIT 1), md5(v_snapshot::text),
    v_order.sales_order_value, v_order.advance_required, v_snapshot->>'advance_rule_version', p_change_reason, p_correlation_id, p_idempotency_key, p_actor_id) RETURNING id INTO v_id;
  UPDATE public.orders SET commercial_current_version=v_version, commercial_versioned_at=statement_timestamp() WHERE id=p_order_id;
  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.recalculate_customer_app_order_financials(p_order_id uuid)
RETURNS numeric LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE v_origin text; v_total numeric; v_terms jsonb;
BEGIN
 SELECT o.order_origin INTO v_origin FROM public.orders o WHERE o.id=p_order_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'ORDER_NOT_FOUND' USING ERRCODE='P0002'; END IF;
 IF v_origin IS DISTINCT FROM 'CUSTOMER_APP' THEN RAISE EXCEPTION 'ORDER_SOURCE_MISMATCH' USING ERRCODE='P0001'; END IF;
 v_total:=public.customer_checkout_snapshot_total_v1(p_order_id);
 SELECT policy_terms INTO v_terms FROM public.order_payment_policy_snapshots WHERE order_id=p_order_id;
 IF v_terms IS NOT NULL AND (v_terms->>'order_value_minor')::numeric/100 IS DISTINCT FROM v_total THEN
   RAISE EXCEPTION 'COMMERCIAL_POLICY_SNAPSHOT_TOTAL_MISMATCH' USING ERRCODE='40001';
 END IF;
 UPDATE public.orders SET sales_order_value=v_total,advance_required=CASE WHEN v_terms IS NULL
   THEN public.calculate_sales_order_advance_v1(v_total) ELSE (v_terms->>'advance_required_minor')::numeric/100 END WHERE id=p_order_id;
 RETURN v_total;
END $$;

CREATE OR REPLACE FUNCTION public.get_finance_operations_clearance_facts_v1(
  p_order_id uuid,
  p_pi_id uuid,
  p_commercial_version_id uuid
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_order public.orders%rowtype;
  v_pi public.sales_order_proforma_invoices%rowtype;
  v_version public.sales_order_commercial_versions%rowtype;
  v_payment jsonb;
  v_value numeric;
  v_required numeric;
  v_verified numeric;
  v_wallet_applied numeric;
  v_credit numeric;
  v_covered numeric;
  v_latest_decision text;
  v_latest_event uuid;
  v_terms jsonb;
  v_policy_no_advance boolean := false;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_internal_staff(auth.uid()) THEN
    RAISE EXCEPTION 'FINANCE_CLEARANCE_FACTS_INTERNAL_ONLY' USING ERRCODE = '42501';
  END IF;

  PERFORM public.assert_order_payment_binding_v1(p_order_id, p_pi_id, p_commercial_version_id);
  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id;
  SELECT * INTO v_pi FROM public.sales_order_proforma_invoices
   WHERE id = p_pi_id AND order_id = p_order_id AND commercial_version_id = p_commercial_version_id;
  SELECT * INTO v_version FROM public.sales_order_commercial_versions
   WHERE id = p_commercial_version_id AND order_id = p_order_id;
  IF v_order.company_id IS NULL OR v_pi.id IS NULL OR v_version.id IS NULL THEN
    RAISE EXCEPTION 'FINANCE_CLEARANCE_BINDING_INCOMPLETE' USING ERRCODE = '40001';
  END IF;

  v_value := v_version.sales_order_value;
  v_required := v_version.advance_required;
  IF v_version.advance_rule_version='OA-FIN-PAY-002' THEN
    SELECT policy_terms INTO v_terms FROM public.order_payment_policy_snapshots WHERE order_id=p_order_id AND company_id=v_order.company_id;
    IF v_terms IS NULL OR v_terms IS DISTINCT FROM v_version.commercial_snapshot->'payment_policy'
       OR (v_terms->>'order_value_minor')::numeric/100 IS DISTINCT FROM v_value
       OR (v_terms->>'advance_required_minor')::numeric/100 IS DISTINCT FROM v_required THEN
       RAISE EXCEPTION 'FINANCE_CLEARANCE_POLICY_BINDING_MISMATCH' USING ERRCODE='40001';
    END IF;
    v_policy_no_advance:=coalesce((v_terms->>'production_without_advance')::boolean,false);
  END IF;
  IF v_value IS NULL OR v_value < 0 OR v_required IS NULL OR v_required < 0
     OR (v_value > 0 AND v_required <= 0 AND (v_terms->>'advance_tier') IS DISTINCT FROM 'zero')
     OR v_pi.frozen_commercial_snapshot IS DISTINCT FROM v_version.commercial_snapshot
     OR v_pi.frozen_snapshot_fingerprint IS DISTINCT FROM v_version.snapshot_fingerprint
     OR md5(v_pi.frozen_commercial_snapshot::text) IS DISTINCT FROM v_pi.frozen_snapshot_fingerprint
     OR (v_pi.frozen_commercial_snapshot ->> 'sales_order_value')::numeric IS DISTINCT FROM v_value
     OR (v_pi.frozen_commercial_snapshot ->> 'advance_required')::numeric IS DISTINCT FROM v_required THEN
    RAISE EXCEPTION 'FINANCE_CLEARANCE_COMMERCIAL_TRUTH_INCOMPLETE' USING ERRCODE = '40001';
  END IF;

  v_payment := public.get_order_payment_facts_v1(p_pi_id);
  v_verified := coalesce((v_payment ->> 'verified_total')::numeric, 0);

  -- Only a positive, still-effective governed debit applied to this exact
  -- commercial obligation contributes. A later reversal_of_id removes the
  -- original debit from coverage instead of leaving stale funding behind.
  SELECT coalesce(sum(w.amount), 0) INTO v_wallet_applied
    FROM public.wallet_transactions w
   WHERE w.order_id = p_order_id
     AND w.proforma_invoice_id = p_pi_id
     AND w.commercial_version_id = p_commercial_version_id
     AND w.direction = 'debit'
     AND w.amount > 0
     AND NOT EXISTS (
       SELECT 1 FROM public.wallet_transactions r
        WHERE r.reversal_of_id = w.id
     );

  SELECT coalesce(sum(c.requested_amount), 0) INTO v_credit
    FROM public.credit_requests c
   WHERE c.order_id = p_order_id
     AND c.proforma_invoice_id = p_pi_id
     AND c.commercial_version_id = p_commercial_version_id
     AND c.status = 'approved'
     AND c.requested_amount > 0
     AND (c.expires_at IS NULL OR c.expires_at > statement_timestamp());

  v_covered := v_verified + v_wallet_applied + v_credit;

  SELECT e.id, e.decision INTO v_latest_event, v_latest_decision
    FROM public.finance_clearance_events e
   WHERE e.order_id = p_order_id AND e.clearance_type = 'OPERATIONS'
   ORDER BY e.created_at DESC, e.id DESC LIMIT 1;

  RETURN jsonb_build_object(
    'order_id', p_order_id,
    'company_id', v_order.company_id,
    'pi_id', p_pi_id,
    'commercial_version_id', p_commercial_version_id,
    'commercial_value', v_value,
    'advance_rule_version', v_version.advance_rule_version,
    'required_advance', v_required,
    'verified_payment_amount', v_verified,
    'wallet_applied_amount', v_wallet_applied,
    'approved_credit_amount', v_credit,
    'covered_amount', v_covered,
    'eligible_for_operations_clearance', (v_policy_no_advance OR (v_covered >= v_required AND (v_required>0 OR v_terms IS NULL OR v_covered>=v_value))),
    'approved_production_without_advance',v_policy_no_advance,
    'latest_clearance_event_id', v_latest_event,
    'latest_clearance_decision', v_latest_decision,
    'payment_facts', v_payment,
    'facts_as_of', statement_timestamp(),
    'payment_verified_is_not_clearance', true,
    'advance_requirement_is_frozen_commercial_truth', true,
    'wallet_coverage_excludes_reversed_debits', true
  );
END;
$$;


REVOKE ALL ON FUNCTION public.customer_checkout_quote_v1() FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.customer_checkout_quote_v1() TO authenticated;
REVOKE ALL ON FUNCTION public.submit_customer_order_quoted_v1(text,text,date) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.submit_customer_order_quoted_v1(text,text,date) TO authenticated;
REVOKE ALL ON FUNCTION public.submit_customer_order_v1(text,date) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.submit_customer_order_v1(text,date) TO service_role;
REVOKE ALL ON FUNCTION public.build_sales_order_commercial_snapshot_v1(uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.create_sales_order_commercial_version_v1(uuid,text,text,text,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.create_sales_order_commercial_version_v1(uuid,text,text,text,uuid) TO service_role;
REVOKE ALL ON FUNCTION public.recalculate_customer_app_order_financials(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.recalculate_customer_app_order_financials(uuid) TO service_role;
REVOKE ALL ON FUNCTION public.get_finance_operations_clearance_facts_v1(uuid,uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_finance_operations_clearance_facts_v1(uuid,uuid,uuid) TO authenticated;


-- Accepted terms are facts only. No client can change policy or acceptance time.
CREATE FUNCTION public.get_accepted_order_payment_policy_v1(p_order_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,public,auth
AS $$
DECLARE v_order public.orders%ROWTYPE; v_snapshot public.order_payment_policy_snapshots%ROWTYPE;
BEGIN
 IF auth.uid() IS NULL THEN RAISE EXCEPTION 'PAYMENT_POLICY_AUTH_REQUIRED' USING ERRCODE='42501'; END IF;
 SELECT * INTO v_order FROM public.orders WHERE id=p_order_id;
 IF NOT FOUND OR v_order.company_id IS NULL OR (NOT coalesce(public.is_internal_staff(auth.uid()),false) AND v_order.company_id IS DISTINCT FROM public.customer_buyer_eligible_company_id()) THEN
   RAISE EXCEPTION 'PAYMENT_POLICY_SCOPE_REQUIRED' USING ERRCODE='42501';
 END IF;
 SELECT * INTO v_snapshot FROM public.order_payment_policy_snapshots WHERE order_id=p_order_id AND company_id=v_order.company_id;
 IF NOT FOUND THEN RETURN jsonb_build_object('contract','OA-FIN-PAY-002','order_id',p_order_id,'company_id',v_order.company_id,'available',false); END IF;
 RETURN v_snapshot.policy_terms||jsonb_build_object('order_id',p_order_id,'available',true,
  'accepted_at',v_snapshot.accepted_at,'transfer_expires_at',v_snapshot.transfer_expires_at,
  'transfer_window_state',CASE WHEN statement_timestamp()<v_snapshot.transfer_expires_at THEN 'open' ELSE 'refresh_required' END,
  'provider_required',false);
END;
$$;
REVOKE ALL ON FUNCTION public.get_accepted_order_payment_policy_v1(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_accepted_order_payment_policy_v1(uuid) TO authenticated;

-- Offline declarations are evidence inbox records, NOT recognized receipts or
-- an alternative balance ledger. In particular, a declaration of cash is not
-- permission to accept cash, and a cheque declaration is not realization.
CREATE TABLE public.offline_collection_declarations (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 company_id uuid NOT NULL REFERENCES public.companies(id),
 order_id uuid NOT NULL REFERENCES public.orders(id),
 pi_id uuid NOT NULL REFERENCES public.sales_order_proforma_invoices(id),
 commercial_version_id uuid NOT NULL REFERENCES public.sales_order_commercial_versions(id),
 mode text NOT NULL CHECK(mode IN ('bank_transfer','export_swift','branch_cash','in_hand_cash','cheque_dd')),
 amount_minor bigint NOT NULL CHECK(amount_minor BETWEEN 1 AND 9007199254740991),
 currency text NOT NULL CHECK(currency ~ '^[A-Z]{3}$'),
 evidence_reference text NOT NULL CHECK(length(btrim(evidence_reference)) BETWEEN 1 AND 512),
 declared_reference text NOT NULL CHECK(length(btrim(declared_reference)) BETWEEN 1 AND 128),
 declared_occurred_at timestamptz NOT NULL,
 declared_details jsonb NOT NULL CHECK(jsonb_typeof(declared_details)='object'),
 declared_by uuid NOT NULL REFERENCES auth.users(id),
 request_key text NOT NULL CHECK(request_key ~ '^[A-Za-z0-9._-]{16,128}$'),
 created_at timestamptz NOT NULL DEFAULT statement_timestamp(),
 UNIQUE(company_id,request_key),
 CHECK(mode NOT IN ('branch_cash','in_hand_cash','cheque_dd') OR currency='INR')
);
ALTER TABLE public.offline_collection_declarations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.offline_collection_declarations FROM PUBLIC,anon,authenticated,service_role;
CREATE INDEX offline_collection_declarations_company_queue_idx ON public.offline_collection_declarations(company_id,created_at DESC,id);
CREATE TRIGGER offline_collection_declarations_immutable BEFORE UPDATE OR DELETE ON public.offline_collection_declarations
 FOR EACH ROW EXECUTE FUNCTION public.prevent_company_commercial_policy_rewrite_v1();

-- Keep the metadata contract small and mode-specific. Proof references and
-- remitter details are untrusted declarations until a verified storage/bank
-- authority resolves them. A buyer cannot supply a collecting staff identity.
CREATE FUNCTION public.validate_offline_collection_details_internal_v1(p_mode text,p_details jsonb)
RETURNS boolean LANGUAGE plpgsql IMMUTABLE SET search_path=pg_catalog,public
AS $$
DECLARE v_required text[]; v_allowed text[]; v_key text;
BEGIN
 IF p_details IS NULL OR jsonb_typeof(p_details)<>'object' OR octet_length(p_details::text)>4096 THEN RETURN false; END IF;
 CASE p_mode
 WHEN 'bank_transfer' THEN
   v_required:=ARRAY['network','payer_reference']; v_allowed:=v_required;
   IF coalesce(p_details->>'network','') NOT IN ('NEFT','RTGS','IMPS','UPI') THEN RETURN false; END IF;
 WHEN 'export_swift' THEN
   v_required:=ARRAY['remitter_reference','remitting_bank','message_type']; v_allowed:=v_required;
   IF (p_details->>'message_type') IS DISTINCT FROM 'MT103' THEN RETURN false; END IF;
 WHEN 'branch_cash' THEN
   v_required:=ARRAY['branch','depositor_reference']; v_allowed:=v_required;
 WHEN 'in_hand_cash' THEN
   v_required:=ARRAY['location','payer_reference']; v_allowed:=v_required;
 WHEN 'cheque_dd' THEN
   v_required:=ARRAY['instrument_type','instrument_number','instrument_date','issuing_bank','drawer_reference','account_payee'];
   v_allowed:=v_required||ARRAY['branch','handover_location'];
   IF coalesce(p_details->>'instrument_type','') NOT IN ('cheque','dd')
      OR p_details->'account_payee' IS DISTINCT FROM 'true'::jsonb
      OR coalesce(p_details->>'instrument_date','') !~ '^\d{4}-\d{2}-\d{2}$' THEN RETURN false; END IF;
   BEGIN
     PERFORM (p_details->>'instrument_date')::date;
   EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN RETURN false;
   END;
 ELSE RETURN false;
 END CASE;
 FOREACH v_key IN ARRAY v_required LOOP
   IF NOT (p_details ? v_key) THEN RETURN false; END IF;
 END LOOP;
 FOR v_key IN SELECT jsonb_object_keys(p_details) LOOP
   IF NOT(v_key=ANY(v_allowed)) THEN RETURN false; END IF;
   IF v_key<>'account_payee' AND (jsonb_typeof(p_details->v_key)<>'string'
      OR length(btrim(p_details->>v_key)) NOT BETWEEN 1 AND 256) THEN RETURN false; END IF;
 END LOOP;
 RETURN true;
END;
$$;
REVOKE ALL ON FUNCTION public.validate_offline_collection_details_internal_v1(text,jsonb) FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.record_offline_collection_declaration_v1(
 p_order_id uuid,p_pi_id uuid,p_commercial_version_id uuid,p_mode text,
 p_amount_minor bigint,p_currency text,p_declared_reference text,p_occurred_at timestamptz,
 p_evidence_reference text,p_details jsonb,p_idempotency_key text
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public,auth
AS $$
DECLARE v_actor uuid:=auth.uid(); v_order public.orders%ROWTYPE; v_existing public.offline_collection_declarations%ROWTYPE; v_id uuid;
BEGIN
 IF v_actor IS NULL THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_AUTH_REQUIRED' USING ERRCODE='42501'; END IF;
 SELECT * INTO v_order FROM public.orders WHERE id=p_order_id;
 IF NOT FOUND OR v_order.company_id IS NULL THEN RAISE EXCEPTION 'OFFLINE_COLLECTION_SCOPE_REQUIRED' USING ERRCODE='42501'; END IF;
 IF coalesce(public.is_internal_staff(v_actor),false) THEN
   PERFORM public.assert_credit_actor_v1(v_actor,'SHORT_TERM');
 ELSIF v_order.company_id IS DISTINCT FROM public.customer_buyer_eligible_company_id() THEN
   RAISE EXCEPTION 'OFFLINE_COLLECTION_SCOPE_REQUIRED' USING ERRCODE='42501';
 END IF;
 IF p_amount_minor IS NULL OR p_amount_minor NOT BETWEEN 1 AND 9007199254740991
    OR p_currency IS NULL OR p_currency !~ '^[A-Z]{3}$'
    OR (p_mode IN ('bank_transfer','branch_cash','in_hand_cash','cheque_dd') AND p_currency<>'INR')
    OR p_declared_reference IS NULL OR length(btrim(p_declared_reference)) NOT BETWEEN 1 AND 128
    OR p_occurred_at IS NULL OR p_occurred_at>statement_timestamp()+interval '5 minutes'
    OR p_evidence_reference IS NULL OR length(btrim(p_evidence_reference)) NOT BETWEEN 1 AND 512
    OR p_idempotency_key IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9._-]{16,128}$'
    OR NOT public.validate_offline_collection_details_internal_v1(p_mode,p_details) THEN
   RAISE EXCEPTION 'OFFLINE_COLLECTION_EVIDENCE_INVALID' USING ERRCODE='22023';
 END IF;
 -- Company-scoped idempotent declarations do not reserve a global UTR: an
 -- unverified buyer declaration must never squat another company's receipt.
 PERFORM pg_advisory_xact_lock(hashtextextended('offline-collection-declaration:'||v_order.company_id::text||':'||p_idempotency_key,0));
 SELECT * INTO v_existing FROM public.offline_collection_declarations
  WHERE company_id=v_order.company_id AND request_key=p_idempotency_key;
 IF FOUND THEN
   IF v_existing.declared_by IS DISTINCT FROM v_actor OR v_existing.order_id IS DISTINCT FROM p_order_id
    OR v_existing.pi_id IS DISTINCT FROM p_pi_id OR v_existing.commercial_version_id IS DISTINCT FROM p_commercial_version_id
    OR v_existing.mode IS DISTINCT FROM p_mode OR v_existing.amount_minor IS DISTINCT FROM p_amount_minor
    OR v_existing.currency IS DISTINCT FROM p_currency OR v_existing.declared_reference IS DISTINCT FROM btrim(p_declared_reference)
    OR v_existing.declared_occurred_at IS DISTINCT FROM p_occurred_at
    OR v_existing.evidence_reference IS DISTINCT FROM btrim(p_evidence_reference)
    OR v_existing.declared_details IS DISTINCT FROM p_details THEN
      RAISE EXCEPTION 'OFFLINE_COLLECTION_IDEMPOTENCY_CONFLICT' USING ERRCODE='23505';
   END IF;
   RETURN v_existing.id;
 END IF;
 PERFORM public.assert_order_payment_binding_v1(p_order_id,p_pi_id,p_commercial_version_id);
 INSERT INTO public.offline_collection_declarations(company_id,order_id,pi_id,commercial_version_id,mode,amount_minor,currency,
   evidence_reference,declared_reference,declared_occurred_at,declared_details,declared_by,request_key)
 VALUES(v_order.company_id,p_order_id,p_pi_id,p_commercial_version_id,p_mode,p_amount_minor,p_currency,
   btrim(p_evidence_reference),btrim(p_declared_reference),p_occurred_at,p_details,v_actor,p_idempotency_key)
 RETURNING id INTO v_id;
 RETURN v_id;
END;
$$;
REVOKE ALL ON FUNCTION public.record_offline_collection_declaration_v1(uuid,uuid,uuid,text,bigint,text,text,timestamptz,text,jsonb,text)
 FROM PUBLIC,anon,authenticated,service_role;
-- Mutation activation held until private proof ownership, collector authority,
-- cross-channel cash control and canonical posting paths are certified.

CREATE FUNCTION public.list_offline_collection_finance_v1(p_company_id uuid)
RETURNS TABLE(declaration_id uuid,company_id uuid,order_id uuid,mode text,amount_minor bigint,currency text,
 declared_reference text,declared_occurred_at timestamptz,review_state text,cash_authorization_ready boolean)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,public,auth
AS $$
DECLARE v_role text;
BEGIN
 v_role:=public.assert_credit_actor_v1(auth.uid(),'SHORT_TERM');
 IF v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','FINANCE_EXEC','ADMIN','SUPER_ADMIN','OWNER') THEN
   RAISE EXCEPTION 'OFFLINE_COLLECTION_FINANCE_REQUIRED' USING ERRCODE='42501';
 END IF;
 RETURN QUERY SELECT d.id,d.company_id,d.order_id,d.mode,d.amount_minor,d.currency,d.declared_reference,d.declared_occurred_at,
   CASE WHEN d.mode IN ('branch_cash','in_hand_cash') AND d.amount_minor>=20000000 THEN 'cash_threshold_exception'
        WHEN d.mode IN ('branch_cash','in_hand_cash') THEN 'cash_aggregate_screening_required'
        WHEN d.mode='cheque_dd' THEN 'realization_required' ELSE 'bank_match_required' END,
   false
 FROM public.offline_collection_declarations d WHERE d.company_id=p_company_id ORDER BY d.created_at DESC,d.id LIMIT 100;
END;
$$;
REVOKE ALL ON FUNCTION public.list_offline_collection_finance_v1(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.list_offline_collection_finance_v1(uuid) TO authenticated;

-- Repayment review projection: credit grants fund clearance but are not cash.
-- Do not use the legacy AR ageing projection (which subtracts approved credit)
-- as the zero-overdue authority. Due-date reconciliation, actual adjustments,
-- historic receipt mapping and reservation authority must be certified first.
CREATE FUNCTION public.get_company_repayment_review_v1(p_company_id uuid)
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
   'due_date_confirmed',false
 ) ORDER BY q.invoice_date,q.id),'[]'::jsonb) INTO v_rows
 FROM (
   SELECT fi.*,
    coalesce((SELECT sum(p.verified_amount) FROM public.order_payments p
      WHERE p.company_id=fi.company_id AND p.order_id=fi.order_id AND p.proforma_invoice_id=fi.proforma_invoice_id
        AND p.commercial_version_id=fi.commercial_version_id AND p.currency=fi.currency
        AND p.status='verified' AND coalesce(p.reversal_status,'none')='none'),0) AS cash_verified,
    coalesce((SELECT sum(w.amount) FROM public.wallet_transactions w
      WHERE w.company_id=fi.company_id AND w.order_id=fi.order_id AND w.proforma_invoice_id=fi.proforma_invoice_id
        AND w.commercial_version_id=fi.commercial_version_id AND w.currency=fi.currency AND w.direction='debit'
        AND NOT EXISTS(SELECT 1 FROM public.wallet_transactions rr WHERE rr.reversal_of_id=w.id)),0) AS wallet_applied,
    CASE WHEN fi.currency='INR' THEN coalesce((SELECT sum(cr.requested_amount) FROM public.credit_requests cr
      WHERE cr.company_id=fi.company_id AND cr.order_id=fi.order_id AND cr.proforma_invoice_id=fi.proforma_invoice_id
        AND cr.commercial_version_id=fi.commercial_version_id AND cr.status='approved'
        AND (cr.expires_at IS NULL OR cr.expires_at>statement_timestamp())),0) ELSE 0 END AS approved_credit,
    (SELECT count(*) FROM public.commercial_adjustments a WHERE a.final_invoice_id=fi.id) AS adjustment_count,
    EXISTS(SELECT 1 FROM public.final_invoices f2 WHERE f2.id<>fi.id AND f2.proforma_invoice_id=fi.proforma_invoice_id
      AND f2.status='ISSUED') AS ambiguous_invoice_binding
   FROM public.final_invoices fi WHERE fi.company_id=p_company_id AND fi.status='ISSUED'
   ORDER BY fi.invoice_date DESC,fi.id LIMIT 100
 ) q;
 RETURN jsonb_build_object('contract','OA-FIN-PAY-002','company_id',p_company_id,
   'credit_is_repayment',false,'auto_credit_authorization_ready',false,'review_only',true,
   'truncated', (SELECT count(*)>100 FROM public.final_invoices fi WHERE fi.company_id=p_company_id AND fi.status='ISSUED'),
   'rows',v_rows,'facts_as_of',statement_timestamp());
END;
$$;
REVOKE ALL ON FUNCTION public.get_company_repayment_review_v1(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_company_repayment_review_v1(uuid) TO authenticated;

-- Preserve the existing QA-only reservation ACL and positive-advance/expiry guards.
-- This compatibility change neither activates Easebuzz nor modifies its Edge adapter.
create or replace function public.reserve_qa_buyer_payment_v1(
  p_company_id uuid, p_order_id uuid, p_key text, p_fingerprint text
)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_order public.orders;
  v_draft_id uuid;
  v_quote jsonb;
  v_frozen_policy jsonb;
  v_expiry timestamptz;
  v_session public.qa_buyer_payment_sessions;
begin
  if p_key is null or p_key !~ '^[A-Za-z0-9._-]{16,128}$'
    or p_fingerprint is null or p_fingerprint !~ '^[a-f0-9]{32}$' then
    raise exception 'PAYMENT_INPUT_INVALID' using errcode = '22023';
  end if;

  select * into v_order from public.orders o
    where o.id = p_order_id and o.company_id = p_company_id and o.order_origin = 'CUSTOMER_APP'
    for update;
  if not found or coalesce(v_order.payment_status,'') not in ('unpaid','pending','awaiting_receipt')
      or coalesce(v_order.status,'') not in ('submitted','awaiting_advance','awaiting_payment') then
    raise exception 'PAYMENT_ORDER_FORBIDDEN' using errcode = '42501';
  end if;
  select d.id into strict v_draft_id from public.customer_order_drafts d
    where d.promoted_order_id = v_order.id and d.company_id = p_company_id;
  v_quote := jsonb_build_object('draft_id', v_draft_id,
    'lines', (select coalesce(jsonb_agg(s.line order by (s.line->>'product_id')::uuid), '[]'::jsonb)
      from jsonb_array_elements(v_order.checkout_snapshot) as s(line)),
    'sales_order_value', v_order.sales_order_value, 'advance_required', v_order.advance_required);
  -- Reconstruct the exact accepted quote; a policy-free historical order keeps its legacy digest.
  select s.policy_terms into v_frozen_policy from public.order_payment_policy_snapshots s
    where s.order_id = v_order.id and s.company_id = p_company_id;
  if v_frozen_policy is not null then
    v_quote := v_quote || jsonb_build_object('payment_policy', v_frozen_policy);
  end if;
  if md5(v_quote::text) is distinct from p_fingerprint
    or v_order.advance_required is null or v_order.advance_required <= 0
    or v_order.advance_required * 100 <> trunc(v_order.advance_required * 100)
    or v_order.advance_required * 100 > 9007199254740991
    or jsonb_array_length(v_quote->'lines') = 0
    or exists (select 1 from jsonb_array_elements(v_quote->'lines') s(line)
      where s.line->>'currency' is distinct from 'INR') then
    raise exception 'PAYMENT_QUOTE_CHANGED' using errcode = '22023';
  end if;
  select q.expires_at into v_expiry from public.customer_checkout_quote_issues q
    where q.company_id = p_company_id and q.draft_id = v_draft_id and q.fingerprint = p_fingerprint
      and q.expires_at <= q.issued_at + public.customer_checkout_quote_ttl_v1()
    for share;
  if v_expiry is null or v_expiry <= clock_timestamp() then
    raise exception 'PAYMENT_QUOTE_EXPIRED' using errcode = '22023';
  end if;

  select * into v_session from public.qa_buyer_payment_sessions s where s.order_id = p_order_id;
  if found then
    if v_session.idempotency_key <> p_key or v_session.quote_fingerprint <> p_fingerprint
      or v_session.expires_at <= clock_timestamp()
      or v_session.sandbox_paid_at is not null then
      raise exception 'PAYMENT_RESERVATION_CONFLICT' using errcode = '23505';
    end if;
    return to_jsonb(v_session) || jsonb_build_object('created', false);
  end if;
  insert into public.qa_buyer_payment_sessions (company_id,order_id,idempotency_key,quote_fingerprint,amount_minor,expires_at)
    values (p_company_id,p_order_id,p_key,p_fingerprint,(v_order.advance_required * 100)::bigint,v_expiry)
    returning * into v_session;
  return to_jsonb(v_session) || jsonb_build_object('created', true);
end;
$$;


revoke all on function public.reserve_qa_buyer_payment_v1(uuid,uuid,text,text) from public, anon, authenticated, service_role;
grant execute on function public.reserve_qa_buyer_payment_v1(uuid,uuid,text,text) to service_role;
