-- WA-05 / WA-01: additive read-only RPCs. Existing mutation and rollout holds remain unchanged.
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

-- Company selection follows the existing internal Finance read authority.
-- No raw table access: SECURITY DEFINER is necessary to read the revoked ledgers.
CREATE FUNCTION public.list_final_invoice_credit_terms_v1(
  p_company_id uuid,
  p_final_invoice_id uuid DEFAULT NULL,
  p_proposal_id uuid DEFAULT NULL,
  p_after_proposal_id uuid DEFAULT NULL,
  p_limit integer DEFAULT 50
)
RETURNS TABLE (
  proposal_id uuid, company_id uuid, final_invoice_id uuid, invoice_number text,
  commercial_version_id uuid, version integer, credit_days integer,
  proposed_by uuid, proposed_at timestamptz, proposal_reason text, proposal_evidence_reference text,
  approved_by uuid, approved_at timestamptz, approval_reason text, approval_evidence_reference text,
  approval_state text, is_current boolean
)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_actor uuid := auth.uid();
  v_role text;
BEGIN
  IF v_actor IS NULL OR NOT coalesce(public.is_internal_staff(v_actor), false)
     OR NOT EXISTS (SELECT 1 FROM public.users u WHERE u.id = v_actor AND u.is_active AND u.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'CREDIT_TERM_READ_FORBIDDEN' USING ERRCODE = '42501';
  END IF;
  v_role := public.assert_credit_actor_v1(v_actor, 'SHORT_TERM');
  IF v_role IS NULL OR v_role NOT IN ('FINANCE_HEAD','FINANCE_EXEC','OWNER','ADMIN','SUPER_ADMIN') THEN
    RAISE EXCEPTION 'CREDIT_TERM_READ_FORBIDDEN' USING ERRCODE = '42501';
  END IF;
  IF p_company_id IS NULL OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100
     OR (p_proposal_id IS NOT NULL AND p_after_proposal_id IS NOT NULL) THEN
    RAISE EXCEPTION 'CREDIT_TERM_READ_SCOPE_INVALID' USING ERRCODE = '22023';
  END IF;
  RETURN QUERY
    SELECT p.id, p.company_id, p.final_invoice_id, fi.invoice_number,
      p.commercial_version_id, p.version, p.credit_days,
      p.proposed_by, p.proposed_at, p.reason, p.evidence_reference,
      a.approved_by, a.approved_at, a.reason, a.evidence_reference,
      CASE WHEN a.proposal_id IS NULL THEN 'pending'::text ELSE 'approved'::text END,
      (fi.status = 'ISSUED' AND fi.commercial_version_id = p.commercial_version_id
        AND NOT EXISTS (SELECT 1 FROM public.final_invoice_credit_term_proposals newer
          WHERE newer.final_invoice_id = p.final_invoice_id AND newer.company_id = p.company_id
            AND newer.version > p.version))
    FROM public.final_invoice_credit_term_proposals p
    JOIN public.final_invoices fi ON fi.id = p.final_invoice_id AND fi.company_id = p.company_id
    LEFT JOIN public.final_invoice_credit_term_approvals a ON a.proposal_id = p.id
    WHERE p.company_id = p_company_id
      AND (p_final_invoice_id IS NULL OR p.final_invoice_id = p_final_invoice_id)
      AND (p_proposal_id IS NULL OR p.id = p_proposal_id)
      AND (p_after_proposal_id IS NULL OR p.id > p_after_proposal_id)
    ORDER BY p.id
    LIMIT p_limit;
END;
$$;
REVOKE ALL ON FUNCTION public.list_final_invoice_credit_terms_v1(uuid,uuid,uuid,uuid,integer) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.list_final_invoice_credit_terms_v1(uuid,uuid,uuid,uuid,integer) TO authenticated;
COMMENT ON FUNCTION public.list_final_invoice_credit_terms_v1(uuid,uuid,uuid,uuid,integer) IS
  'WA-05: internal Finance AAL2 company-scoped read, optional exact invoice/proposal filter and UUID keyset pagination. Approval history and current-version eligibility are separate. No authorization to mutate, grant credit or release dispatch.';

-- WA-01: only real producer identities, scoped to the authenticated owner.
-- No fabricated source domain, severity, timestamps or cross-staff visibility.
CREATE FUNCTION public.list_my_ops_triage_items_v1(
  p_after_item_id uuid DEFAULT NULL,
  p_limit integer DEFAULT 50
)
RETURNS TABLE (item_id uuid, source_key text, owner_id uuid, hard_stop boolean)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE v_actor uuid := auth.uid();
BEGIN
  IF v_actor IS NULL OR NOT coalesce(public.is_internal_staff(v_actor), false)
     OR NOT EXISTS (SELECT 1 FROM public.users u WHERE u.id = v_actor AND u.is_active AND u.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'TRIAGE_FORBIDDEN' USING ERRCODE = '42501';
  END IF;
  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION 'TRIAGE_READ_LIMIT_INVALID' USING ERRCODE = '22023';
  END IF;
  RETURN QUERY
    SELECT i.id, i.source_key, i.owner_id, i.hard_stop
    FROM public.ops_triage_items i
    WHERE i.owner_id = v_actor AND i.resolved_at IS NULL
      AND (p_after_item_id IS NULL OR i.id > p_after_item_id)
    ORDER BY i.id LIMIT p_limit;
END;
$$;
REVOKE ALL ON FUNCTION public.list_my_ops_triage_items_v1(uuid,integer) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.list_my_ops_triage_items_v1(uuid,integer) TO authenticated;
COMMENT ON FUNCTION public.list_my_ops_triage_items_v1(uuid,integer) IS
  'WA-01: authenticated active internal staff read of own unresolved producer items, including hard stops. Pair with existing actor-specific snooze list; no writes or producer generation.';

-- Support bounded keyset reads without widening any table privileges.
CREATE INDEX IF NOT EXISTS final_invoice_credit_terms_company_id_idx
  ON public.final_invoice_credit_term_proposals(company_id,id);
CREATE INDEX IF NOT EXISTS ops_triage_open_owner_id_idx
  ON public.ops_triage_items(owner_id,id) WHERE resolved_at IS NULL;
