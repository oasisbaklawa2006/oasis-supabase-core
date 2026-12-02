-- Per-draft promotion claim: serialises byte promotion, approval and cleanup for one draft.
--
-- Why: the Edge Function copies bytes (Storage) and then approves (database) in separate steps. A
-- status read followed by a Storage delete cannot be made race-free, so a losing or failed attempt
-- could delete the object that a concurrent attempt's approval references. This migration makes the
-- DATABASE the arbiter, using the draft row lock that approval already takes:
--   claim    -> state 'claimed' + token (lease). A second claim while one is live returns 'busy'.
--   approve  -> requires the live token; marks the claim 'approved' in the SAME transaction.
--   release  -> under the draft row lock: if the draft/claim is approved, cleanup is FORBIDDEN;
--               otherwise the claim moves to 'cleanup', after which approval can no longer succeed
--               (it needs state 'claimed'), so deleting the object is safe.
--   done     -> 'released' once the object is removed.
-- A claim stuck in 'claimed'/'cleanup' past its lease is the durable, queryable record of a retained
-- or orphaned object. Forward-only. Replaces the unmerged 2-argument approval RPC from 20261202091000.
BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

CREATE TABLE public.catalogue_media_promotion_claims_v1 (
  draft_id uuid PRIMARY KEY REFERENCES public.catalogue_media_submissions (id) ON DELETE CASCADE,
  claim_token uuid NOT NULL,
  promoted_path text NOT NULL,
  status text NOT NULL CHECK (status IN ('claimed', 'approved', 'cleanup', 'released')),
  claimed_by uuid NOT NULL,
  claimed_at timestamptz NOT NULL DEFAULT now(),
  lease_expires_at timestamptz NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.catalogue_media_promotion_claims_v1 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.catalogue_media_promotion_claims_v1 FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.catalogue_media_promotion_claims_v1 TO service_role;
COMMENT ON TABLE public.catalogue_media_promotion_claims_v1 IS
  'Per-draft promotion claim. Rows in claimed/cleanup past lease_expires_at identify retained or orphaned promoted objects (operator-visible). No client policies by design.';

-- Each claim gets a distinct Storage key. Even a delayed delete from an earlier claim cannot
-- address a successor's object. The base plan is not itself a publishable destination.
CREATE FUNCTION public.catalogue_media_promotion_attempt_path_v1(p_base_path text, p_claim_token uuid)
RETURNS text
LANGUAGE sql
IMMUTABLE STRICT
SET search_path = ''
AS $path$
  SELECT regexp_replace(p_base_path, '\.([a-z0-9]+)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_status text;
  v_plan record;
  v_claim public.catalogue_media_promotion_claims_v1%ROWTYPE;
  v_token uuid := gen_random_uuid();
  v_attempt_path text;
BEGIN
  IF NOT public.is_catalogue_reviewer() THEN
    RAISE EXCEPTION 'Catalogue reviewer permission required';
  END IF;
  SELECT s.status INTO v_status
    FROM public.catalogue_media_submissions s WHERE s.id = p_draft_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Draft not found: %', p_draft_id;
  END IF;
  IF v_status = 'approved' THEN
    RETURN jsonb_build_object('state', 'approved');
  END IF;

  SELECT * INTO v_plan FROM public.catalogue_media_promotion_plan_v1(p_draft_id);

  SELECT * INTO v_claim FROM public.catalogue_media_promotion_claims_v1 WHERE draft_id = p_draft_id FOR UPDATE;
  IF FOUND AND v_claim.status IN ('claimed', 'cleanup') AND v_claim.lease_expires_at > now() THEN
    RETURN jsonb_build_object('state', 'busy');
  END IF;
  -- Preserve unresolved cleanup evidence rather than overwrite the only durable claim row.
  -- Attempt-specific paths also fence a delayed deletion after cleanup_done.
  IF FOUND AND v_claim.status = 'cleanup' THEN
    RETURN jsonb_build_object('state', 'cleanup_pending');
  END IF;

  IF FOUND AND v_claim.status = 'claimed' THEN
    RETURN jsonb_build_object('state', 'recovery_pending');
  END IF;

  v_attempt_path := public.catalogue_media_promotion_attempt_path_v1(v_plan.promoted_path, v_token);
  INSERT INTO public.catalogue_media_promotion_claims_v1
    (draft_id, claim_token, promoted_path, status, claimed_by, lease_expires_at)
  VALUES (p_draft_id, v_token, v_attempt_path, 'claimed', auth.uid(), now() + interval '5 minutes')
  ON CONFLICT (draft_id) DO UPDATE
    SET claim_token = EXCLUDED.claim_token, promoted_path = EXCLUDED.promoted_path, status = 'claimed',
        claimed_by = EXCLUDED.claimed_by, claimed_at = now(),
        lease_expires_at = EXCLUDED.lease_expires_at, updated_at = now();

  RETURN jsonb_build_object(
    'state', 'claimed', 'claim_token', v_token, 'product_id', v_plan.product_id,
    'staging_path', v_plan.staging_path, 'promoted_path', v_attempt_path);
END;
$function$;
REVOKE ALL ON FUNCTION public.catalogue_media_promotion_claim_v1(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.catalogue_media_promotion_claim_v1(uuid) TO authenticated, service_role;

-- Replace the unmerged 2-argument approval RPC with a claim-gated one.
DROP FUNCTION IF EXISTS public.approve_catalogue_media_with_promotion_v1(uuid, text);
CREATE OR REPLACE FUNCTION public.approve_catalogue_media_with_promotion_v1(
  p_draft_id uuid,
  p_public_url text,
  p_claim_token uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_draft public.catalogue_media_submissions%ROWTYPE;
  v_plan record;
  v_claim public.catalogue_media_promotion_claims_v1%ROWTYPE;
  v_expected_url text;
  v_request_host text;
  v_result jsonb;
BEGIN
  IF NOT public.is_catalogue_reviewer() THEN
    RAISE EXCEPTION 'Catalogue reviewer permission required';
  END IF;

  SELECT * INTO v_draft FROM public.catalogue_media_submissions WHERE id = p_draft_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Draft not found: %', p_draft_id;
  END IF;

  SELECT * INTO v_claim FROM public.catalogue_media_promotion_claims_v1 WHERE draft_id = p_draft_id FOR UPDATE;
  IF NOT FOUND OR v_claim.claim_token IS DISTINCT FROM p_claim_token
     OR v_claim.status <> 'claimed' OR v_claim.lease_expires_at <= now() THEN
    RAISE EXCEPTION 'Promotion claim is not held';
  END IF;

  SELECT * INTO v_plan FROM public.catalogue_media_promotion_plan_v1(p_draft_id);
  IF public.catalogue_media_promotion_attempt_path_v1(v_plan.promoted_path, p_claim_token)
     IS DISTINCT FROM v_claim.promoted_path THEN
    RAISE EXCEPTION 'Promotion claim does not match the draft';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM storage.objects o WHERE o.bucket_id = 'product-media' AND o.name = v_claim.promoted_path
  ) THEN
    RAISE EXCEPTION 'Promoted object not found in the approved public bucket';
  END IF;

  BEGIN
    v_request_host := lower(nullif(current_setting('request.headers', true), '')::json ->> 'host');
  EXCEPTION WHEN others THEN
    v_request_host := NULL;
  END;
  IF v_request_host IS NULL OR v_request_host !~ '^[a-z0-9-]+\.supabase\.co$' THEN
    RAISE EXCEPTION 'Request origin unavailable; refusing to bind the public URL';
  END IF;
  v_expected_url := 'https://' || v_request_host || '/storage/v1/object/public/product-media/' || v_claim.promoted_path;
  IF p_public_url IS DISTINCT FROM v_expected_url THEN
    RAISE EXCEPTION 'Public URL does not match the promoted object';
  END IF;

  UPDATE public.catalogue_media_submissions
     SET payload = (v_draft.payload - 'storage_path' - 'storagePath' - 'bucket_id' - 'storage_bucket' - 'fileUrl')
           || jsonb_build_object(
                'file_url', p_public_url,
                'promotion', jsonb_build_object(
                  'source_bucket', 'product-media-staging',
                  'source_path', v_plan.staging_path,
                  'source_owner', v_plan.staged_owner,
                  'promoted_path', v_claim.promoted_path,
                  'promoted_by', auth.uid(),
                  'promoted_at', now())),
         updated_at = now()
   WHERE id = p_draft_id;

  v_result := public.approve_catalogue_draft_internal('catalogue_media_submissions', p_draft_id);

  UPDATE public.catalogue_media_promotion_claims_v1
     SET status = 'approved', updated_at = now()
   WHERE draft_id = p_draft_id;
  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.approve_catalogue_media_with_promotion_v1(uuid, text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.approve_catalogue_media_with_promotion_v1(uuid, text, uuid) TO authenticated, service_role;
COMMENT ON FUNCTION public.approve_catalogue_media_with_promotion_v1(uuid, text, uuid) IS
  'Atomic governed media approval after Edge-side byte promotion: reviewer-only; requires the live per-draft claim token; re-verifies provenance and the promoted object; requires the exact public URL on the serving project origin (fail-closed); calls the existing approval dispatcher and marks the claim approved in the same transaction.';

CREATE OR REPLACE FUNCTION public.catalogue_media_promotion_release_v1(p_draft_id uuid, p_claim_token uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_status text;
  v_claim public.catalogue_media_promotion_claims_v1%ROWTYPE;
BEGIN
  IF NOT public.is_catalogue_reviewer() THEN
    RAISE EXCEPTION 'Catalogue reviewer permission required';
  END IF;
  -- Same lock order as approval (draft row, then claim row), so release waits for any in-flight approval.
  SELECT s.status INTO v_status
    FROM public.catalogue_media_submissions s WHERE s.id = p_draft_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('cleanup_allowed', false, 'reason', 'draft_not_found');
  END IF;
  SELECT * INTO v_claim FROM public.catalogue_media_promotion_claims_v1 WHERE draft_id = p_draft_id FOR UPDATE;
  IF NOT FOUND OR v_claim.claim_token IS DISTINCT FROM p_claim_token THEN
    RETURN jsonb_build_object('cleanup_allowed', false, 'reason', 'claim_not_held');
  END IF;
  IF v_status = 'approved' OR v_claim.status = 'approved' THEN
    RETURN jsonb_build_object('cleanup_allowed', false, 'reason', 'approved');
  END IF;
  IF v_claim.status IN ('claimed', 'cleanup') THEN
    UPDATE public.catalogue_media_promotion_claims_v1
       SET status = 'cleanup', lease_expires_at = now() + interval '5 minutes', updated_at = now()
     WHERE draft_id = p_draft_id;
    RETURN jsonb_build_object('cleanup_allowed', true, 'promoted_path', v_claim.promoted_path);
  END IF;
  RETURN jsonb_build_object('cleanup_allowed', false, 'reason', v_claim.status);
END;
$function$;
REVOKE ALL ON FUNCTION public.catalogue_media_promotion_release_v1(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.catalogue_media_promotion_release_v1(uuid, uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.catalogue_media_promotion_cleanup_done_v1(p_draft_id uuid, p_claim_token uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_rows integer;
BEGIN
  IF NOT public.is_catalogue_reviewer() THEN
    RAISE EXCEPTION 'Catalogue reviewer permission required';
  END IF;
  UPDATE public.catalogue_media_promotion_claims_v1
     SET status = 'released', updated_at = now()
   WHERE draft_id = p_draft_id AND claim_token = p_claim_token AND status = 'cleanup';
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  RETURN v_rows = 1;
END;
$function$;
REVOKE ALL ON FUNCTION public.catalogue_media_promotion_cleanup_done_v1(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.catalogue_media_promotion_cleanup_done_v1(uuid, uuid) TO authenticated, service_role;

COMMIT;
, '/' || p_claim_token::text || '.\1')
$path$;
REVOKE ALL ON FUNCTION public.catalogue_media_promotion_attempt_path_v1(text, uuid)
  FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.catalogue_media_promotion_claim_v1(p_draft_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_status text;
  v_plan record;
  v_claim public.catalogue_media_promotion_claims_v1%ROWTYPE;
  v_token uuid := gen_random_uuid();
BEGIN
  IF NOT public.is_catalogue_reviewer() THEN
    RAISE EXCEPTION 'Catalogue reviewer permission required';
  END IF;
  SELECT s.status INTO v_status
    FROM public.catalogue_media_submissions s WHERE s.id = p_draft_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Draft not found: %', p_draft_id;
  END IF;
  IF v_status = 'approved' THEN
    RETURN jsonb_build_object('state', 'approved');
  END IF;

  SELECT * INTO v_plan FROM public.catalogue_media_promotion_plan_v1(p_draft_id);

  SELECT * INTO v_claim FROM public.catalogue_media_promotion_claims_v1 WHERE draft_id = p_draft_id FOR UPDATE;
  IF FOUND AND v_claim.status IN ('claimed', 'cleanup') AND v_claim.lease_expires_at > now() THEN
    RETURN jsonb_build_object('state', 'busy');
  END IF;
  -- A 'cleanup' claim has handed out deletion authority for the shared deterministic object. Storage
  -- deletion runs outside this transaction, so an expired lease cannot prove it finished or will never
  -- run: a successor could reuse and approve the same path and then lose it to the late delete. Never
  -- re-claim past 'cleanup'; only cleanup_done (or an operator) clears it.
  IF FOUND AND v_claim.status = 'cleanup' THEN
    RETURN jsonb_build_object('state', 'cleanup_pending');
  END IF;

  INSERT INTO public.catalogue_media_promotion_claims_v1
    (draft_id, claim_token, promoted_path, status, claimed_by, lease_expires_at)
  VALUES (p_draft_id, v_token, v_plan.promoted_path, 'claimed', auth.uid(), now() + interval '5 minutes')
  ON CONFLICT (draft_id) DO UPDATE
    SET claim_token = EXCLUDED.claim_token, promoted_path = EXCLUDED.promoted_path, status = 'claimed',
        claimed_by = EXCLUDED.claimed_by, claimed_at = now(),
        lease_expires_at = EXCLUDED.lease_expires_at, updated_at = now();

  RETURN jsonb_build_object(
    'state', 'claimed', 'claim_token', v_token, 'product_id', v_plan.product_id,
    'staging_path', v_plan.staging_path, 'promoted_path', v_plan.promoted_path);
END;
$function$;
REVOKE ALL ON FUNCTION public.catalogue_media_promotion_claim_v1(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.catalogue_media_promotion_claim_v1(uuid) TO authenticated, service_role;

-- Replace the unmerged 2-argument approval RPC with a claim-gated one.
DROP FUNCTION IF EXISTS public.approve_catalogue_media_with_promotion_v1(uuid, text);
CREATE OR REPLACE FUNCTION public.approve_catalogue_media_with_promotion_v1(
  p_draft_id uuid,
  p_public_url text,
  p_claim_token uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_draft public.catalogue_media_submissions%ROWTYPE;
  v_plan record;
  v_claim public.catalogue_media_promotion_claims_v1%ROWTYPE;
  v_expected_url text;
  v_request_host text;
  v_result jsonb;
BEGIN
  IF NOT public.is_catalogue_reviewer() THEN
    RAISE EXCEPTION 'Catalogue reviewer permission required';
  END IF;

  SELECT * INTO v_draft FROM public.catalogue_media_submissions WHERE id = p_draft_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Draft not found: %', p_draft_id;
  END IF;

  SELECT * INTO v_claim FROM public.catalogue_media_promotion_claims_v1 WHERE draft_id = p_draft_id FOR UPDATE;
  IF NOT FOUND OR v_claim.claim_token IS DISTINCT FROM p_claim_token
     OR v_claim.status <> 'claimed' OR v_claim.lease_expires_at <= now() THEN
    RAISE EXCEPTION 'Promotion claim is not held';
  END IF;

  SELECT * INTO v_plan FROM public.catalogue_media_promotion_plan_v1(p_draft_id);
  IF v_plan.promoted_path IS DISTINCT FROM v_claim.promoted_path THEN
    RAISE EXCEPTION 'Promotion claim does not match the draft';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM storage.objects o WHERE o.bucket_id = 'product-media' AND o.name = v_plan.promoted_path
  ) THEN
    RAISE EXCEPTION 'Promoted object not found in the approved public bucket';
  END IF;

  BEGIN
    v_request_host := lower(nullif(current_setting('request.headers', true), '')::json ->> 'host');
  EXCEPTION WHEN others THEN
    v_request_host := NULL;
  END;
  IF v_request_host IS NULL OR v_request_host !~ '^[a-z0-9-]+\.supabase\.co$' THEN
    RAISE EXCEPTION 'Request origin unavailable; refusing to bind the public URL';
  END IF;
  v_expected_url := 'https://' || v_request_host || '/storage/v1/object/public/product-media/' || v_plan.promoted_path;
  IF p_public_url IS DISTINCT FROM v_expected_url THEN
    RAISE EXCEPTION 'Public URL does not match the promoted object';
  END IF;

  UPDATE public.catalogue_media_submissions
     SET payload = (v_draft.payload - 'storage_path' - 'storagePath' - 'bucket_id' - 'storage_bucket' - 'fileUrl')
           || jsonb_build_object(
                'file_url', p_public_url,
                'promotion', jsonb_build_object(
                  'source_bucket', 'product-media-staging',
                  'source_path', v_plan.staging_path,
                  'source_owner', v_plan.staged_owner,
                  'promoted_path', v_plan.promoted_path,
                  'promoted_by', auth.uid(),
                  'promoted_at', now())),
         updated_at = now()
   WHERE id = p_draft_id;

  v_result := public.approve_catalogue_draft_internal('catalogue_media_submissions', p_draft_id);

  UPDATE public.catalogue_media_promotion_claims_v1
     SET status = 'approved', updated_at = now()
   WHERE draft_id = p_draft_id;
  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.approve_catalogue_media_with_promotion_v1(uuid, text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.approve_catalogue_media_with_promotion_v1(uuid, text, uuid) TO authenticated, service_role;
COMMENT ON FUNCTION public.approve_catalogue_media_with_promotion_v1(uuid, text, uuid) IS
  'Atomic governed media approval after Edge-side byte promotion: reviewer-only; requires the live per-draft claim token; re-verifies provenance and the promoted object; requires the exact public URL on the serving project origin (fail-closed); calls the existing approval dispatcher and marks the claim approved in the same transaction.';

CREATE OR REPLACE FUNCTION public.catalogue_media_promotion_release_v1(p_draft_id uuid, p_claim_token uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_status text;
  v_claim public.catalogue_media_promotion_claims_v1%ROWTYPE;
BEGIN
  IF NOT public.is_catalogue_reviewer() THEN
    RAISE EXCEPTION 'Catalogue reviewer permission required';
  END IF;
  -- Same lock order as approval (draft row, then claim row), so release waits for any in-flight approval.
  SELECT s.status INTO v_status
    FROM public.catalogue_media_submissions s WHERE s.id = p_draft_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('cleanup_allowed', false, 'reason', 'draft_not_found');
  END IF;
  SELECT * INTO v_claim FROM public.catalogue_media_promotion_claims_v1 WHERE draft_id = p_draft_id FOR UPDATE;
  IF NOT FOUND OR v_claim.claim_token IS DISTINCT FROM p_claim_token THEN
    RETURN jsonb_build_object('cleanup_allowed', false, 'reason', 'claim_not_held');
  END IF;
  IF v_status = 'approved' OR v_claim.status = 'approved' THEN
    RETURN jsonb_build_object('cleanup_allowed', false, 'reason', 'approved');
  END IF;
  IF v_claim.status IN ('claimed', 'cleanup') THEN
    UPDATE public.catalogue_media_promotion_claims_v1
       SET status = 'cleanup', lease_expires_at = now() + interval '5 minutes', updated_at = now()
     WHERE draft_id = p_draft_id;
    RETURN jsonb_build_object('cleanup_allowed', true, 'promoted_path', v_claim.promoted_path);
  END IF;
  RETURN jsonb_build_object('cleanup_allowed', false, 'reason', v_claim.status);
END;
$function$;
REVOKE ALL ON FUNCTION public.catalogue_media_promotion_release_v1(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.catalogue_media_promotion_release_v1(uuid, uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.catalogue_media_promotion_cleanup_done_v1(p_draft_id uuid, p_claim_token uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_rows integer;
BEGIN
  IF NOT public.is_catalogue_reviewer() THEN
    RAISE EXCEPTION 'Catalogue reviewer permission required';
  END IF;
  UPDATE public.catalogue_media_promotion_claims_v1
     SET status = 'released', updated_at = now()
   WHERE draft_id = p_draft_id AND claim_token = p_claim_token AND status = 'cleanup';
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  RETURN v_rows = 1;
END;
$function$;
REVOKE ALL ON FUNCTION public.catalogue_media_promotion_cleanup_done_v1(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.catalogue_media_promotion_cleanup_done_v1(uuid, uuid) TO authenticated, service_role;

COMMIT;
