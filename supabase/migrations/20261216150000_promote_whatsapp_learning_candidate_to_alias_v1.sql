-- Governed promotion of an approved WhatsApp PRODUCT_ALIAS learning candidate into public.product_aliases.
--
-- Gap closed: whatsapp_review_learning_candidate records an APPROVE_REFERENCE only against an
-- "already-created canonical object" and never creates one (canonical_object_creation_not_performed=true),
-- so no governed path existed to turn a reviewed WhatsApp alias suggestion into a catalogue alias.
--
-- Authority (all must hold; none widens existing authority):
--   1. authenticated caller (auth.uid())
--   2. public.is_internal_staff(caller)              -> active internal staff only (buyers, deactivated users fail)
--   3. public.has_whatsapp_permission('wa.intake.assign') -> same authority as whatsapp_review_learning_candidate
--   4. role ADMIN / SUPER_ADMIN                       -> same authority the product_aliases RLS write policy and
--      public.upsert_product_alias_governed already require; the alias write itself is delegated to that function,
--      so alias normalisation, cross-product collision refusal and write auditing are reused, not re-implemented.
--
-- Idempotency: the candidate row is locked FOR UPDATE. A replay for an already-APPROVED candidate that was promoted
-- to the same product returns the recorded alias without writing again; a replay naming a different product, or a
-- candidate that is REJECTED / SUPERSEDED / not a PRODUCT_ALIAS, fails closed.
-- The reviewer names the product explicitly; proposed_mapping is free-form and is not trusted for product choice.
-- No data is modified by this migration.

CREATE OR REPLACE FUNCTION public.promote_whatsapp_learning_candidate_to_alias_v1(
  p_candidate_id uuid,
  p_product_id uuid,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_actor uuid := auth.uid();
  v_reason text := btrim(coalesce(p_reason, ''));
  v_candidate public.whatsapp_learning_candidates%ROWTYPE;
  v_alias public.product_aliases%ROWTYPE;
BEGIN
  IF v_actor IS NULL
     OR NOT public.is_internal_staff(v_actor)
     OR NOT public.has_whatsapp_permission('wa.intake.assign')
     OR coalesce(public.get_user_role(v_actor), '') NOT IN ('ADMIN', 'SUPER_ADMIN') THEN
    RAISE EXCEPTION 'LEARNING_ALIAS_PROMOTION_FORBIDDEN' USING ERRCODE = '42501';
  END IF;
  IF p_candidate_id IS NULL OR p_product_id IS NULL THEN
    RAISE EXCEPTION 'LEARNING_ALIAS_PROMOTION_INVALID' USING ERRCODE = '22023';
  END IF;
  IF char_length(v_reason) < 5 OR char_length(v_reason) > 1000 THEN
    RAISE EXCEPTION 'LEARNING_ALIAS_PROMOTION_REASON_REQUIRED' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_candidate
  FROM public.whatsapp_learning_candidates
  WHERE id = p_candidate_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'LEARNING_CANDIDATE_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;
  IF v_candidate.candidate_type <> 'PRODUCT_ALIAS' THEN
    RAISE EXCEPTION 'LEARNING_CANDIDATE_NOT_PRODUCT_ALIAS' USING ERRCODE = '22023';
  END IF;

  IF v_candidate.status = 'APPROVED' THEN
    -- Idempotent replay: only for the same product the candidate was already promoted to.
    SELECT * INTO v_alias FROM public.product_aliases WHERE id = v_candidate.promoted_object_id;
    IF v_candidate.promoted_object_type = 'product_alias'
       AND FOUND
       AND v_alias.product_id IS NOT DISTINCT FROM p_product_id THEN
      RETURN jsonb_build_object(
        'candidate', to_jsonb(v_candidate),
        'alias', to_jsonb(v_alias),
        'replayed', true
      );
    END IF;
    RAISE EXCEPTION 'LEARNING_CANDIDATE_ALREADY_PROMOTED' USING ERRCODE = '23505';
  END IF;
  IF v_candidate.status <> 'PENDING_REVIEW' THEN
    RAISE EXCEPTION 'LEARNING_CANDIDATE_NOT_PENDING' USING ERRCODE = '55000';
  END IF;

  -- Alias write is delegated: it re-checks ADMIN/SUPER_ADMIN, normalises, refuses cross-product collisions and audits.
  v_alias := public.upsert_product_alias_governed(p_product_id, v_candidate.observed_value);

  UPDATE public.whatsapp_learning_candidates
  SET status = 'APPROVED',
      reviewed_by = v_actor,
      reviewed_at = statement_timestamp(),
      review_reason = v_reason,
      promoted_object_type = 'product_alias',
      promoted_object_id = v_alias.id
  WHERE id = v_candidate.id
  RETURNING * INTO v_candidate;

  INSERT INTO public.whatsapp_case_events(
    case_id, event_type, actor_id, actor_type, correlation_key, resulting_state, metadata
  ) VALUES (
    v_candidate.case_id, 'LEARNING_CANDIDATE_REVIEWED', v_actor, 'OPERATOR',
    'learning-promoted:' || v_candidate.id::text,
    jsonb_build_object('learning_candidate_id', v_candidate.id, 'status', v_candidate.status),
    jsonb_build_object(
      'review_reason', v_reason,
      'promoted_object_type', v_candidate.promoted_object_type,
      'promoted_object_id', v_candidate.promoted_object_id,
      'canonical_object_created', true
    )
  )
  ON CONFLICT (case_id, correlation_key) DO NOTHING;

  RETURN jsonb_build_object(
    'candidate', to_jsonb(v_candidate),
    'alias', to_jsonb(v_alias),
    'replayed', false
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.promote_whatsapp_learning_candidate_to_alias_v1(uuid, uuid, text)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.promote_whatsapp_learning_candidate_to_alias_v1(uuid, uuid, text)
  TO authenticated;
