-- WA-18 follow-forward compatibility hardening for 20261212050000.
-- Do not rewrite an already applied disposable preview migration.
-- A versioned claim handshake makes old Edge revisions fail before ingest.
BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '120s';

-- Match the three authoritative membership sources of get_my_role_keys().
-- Keep the existing gate_release primary-role predicate unchanged.
CREATE OR REPLACE FUNCTION public.trace_scan_assert_actor_v1(p_actor uuid, p_type text)
RETURNS void LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = '' AS $$
DECLARE v_gate boolean;
BEGIN
  IF current_user <> 'service_role' OR p_actor IS NULL
     OR NOT coalesce(public.is_internal_staff(p_actor),false)
     OR NOT EXISTS (SELECT 1 FROM public.users WHERE id=p_actor AND is_active IS TRUE) THEN
    RAISE EXCEPTION 'SCAN_ACTOR_UNAUTHORIZED' USING ERRCODE='42501';
  END IF;
  v_gate := upper(coalesce(public.get_user_role(p_actor),'')) IN
    ('SECURITY_CONTROL','GATE_SECURITY','ADMIN','SUPER_ADMIN','OWNER');
  IF p_type = 'dispatch_gate' AND v_gate THEN RETURN; END IF;
  IF p_type = 'carton' AND (v_gate OR EXISTS (
    SELECT 1 FROM (
      SELECT upper(u.role) AS role_key FROM public.users u WHERE u.id=p_actor
      UNION
      SELECT upper(p.role) FROM public.profiles p WHERE p.id=p_actor
      UNION
      SELECT upper(r.role_key) FROM public.user_role_map m
      JOIN public.roles r ON r.id=m.role_id
      WHERE m.user_id=p_actor AND coalesce(r.is_active,true)
    ) AS roles
    WHERE role_key IN ('DISPATCH','DISPATCH_HEAD','DISPATCH_MANAGER',
      'DISPATCH_INCHARGE','OPERATIONS_MANAGER','ADMIN','SUPER_ADMIN','OWNER')
  )) THEN RETURN; END IF;
  RAISE EXCEPTION 'SCAN_TYPE_ROLE_REQUIRED' USING ERRCODE='42501';
END $$;
REVOKE ALL ON FUNCTION public.trace_scan_assert_actor_v1(uuid,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.trace_scan_assert_actor_v1(uuid,text) TO service_role;


ALTER FUNCTION public.trace_scan_claim_v1(uuid,uuid,text,jsonb,uuid)
  RENAME TO trace_scan_claim_v2;

-- The old deployed Edge knows only v1; returning a claim would allow it
-- to ignore ingest_allowed. Reject every old submit, including duplicates.
CREATE FUNCTION public.trace_scan_claim_v1(
  p_operator_id uuid,p_session_id uuid,p_idempotency_key text,
  p_payload jsonb,p_scan_history_id uuid DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path = '' AS $$
BEGIN
  RAISE EXCEPTION 'SCAN_CLAIM_PROTOCOL_UPGRADE_REQUIRED' USING ERRCODE='55000';
END $$;
REVOKE ALL ON FUNCTION public.trace_scan_claim_v1(uuid,uuid,text,jsonb,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.trace_scan_claim_v1(uuid,uuid,text,jsonb,uuid) TO service_role;
REVOKE ALL ON FUNCTION public.trace_scan_claim_v2(uuid,uuid,text,jsonb,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.trace_scan_claim_v2(uuid,uuid,text,jsonb,uuid) TO service_role;
COMMIT;
