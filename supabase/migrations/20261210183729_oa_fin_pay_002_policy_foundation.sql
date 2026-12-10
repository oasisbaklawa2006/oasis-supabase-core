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
