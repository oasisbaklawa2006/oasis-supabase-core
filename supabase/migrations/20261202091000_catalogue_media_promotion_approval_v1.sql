-- Governed private-media promotion approval (Core #484 follow-up).
--
-- approve_catalogue_media_submission() only maps a draft's file_url onto product_media; it never copies
-- Storage bytes, and catalogue_media_publication_hold_v2 rejects any payload that still references
-- product-media-staging. This function is the DATABASE half of governed promotion:
--   * the byte copy (product-media-staging -> product-media) is done by the catalogue-media-promote Edge
--     Function with service credentials, BEFORE this call;
--   * this function, in ONE transaction, (1) requires the caller to be a catalogue reviewer, (2) locks the
--     pending create draft, (3) verifies provenance in storage.objects (staged object exists and is owned by
--     the draft's submitter; promoted object exists in the public bucket at the exact deterministic path),
--     (4) swaps the staging reference for the public file_url, (5) calls the existing approval dispatcher.
--     Any failure rolls back the payload change and the approval together.
-- A read-only reviewer preflight runs the same owner/folder checks BEFORE the Edge copy. Forward-only; no bucket, policy or existing function is changed.
BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

-- Shared provenance check. Raises on any violation; returns the plan. Not granted to clients.
CREATE OR REPLACE FUNCTION public.catalogue_media_promotion_plan_v1(p_draft_id uuid)
RETURNS TABLE (product_id uuid, staging_path text, staged_owner text, promoted_path text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_draft public.catalogue_media_submissions%ROWTYPE;
  v_payload jsonb;
  v_ext text;
BEGIN
  SELECT * INTO v_draft FROM public.catalogue_media_submissions WHERE id = p_draft_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Draft not found: %', p_draft_id;
  END IF;
  IF v_draft.status <> 'pending_approval' OR v_draft.operation <> 'create' THEN
    RAISE EXCEPTION 'Only pending_approval create drafts can be promoted';
  END IF;

  v_payload := v_draft.payload;
  product_id := nullif(v_payload ->> 'product_id', '')::uuid;
  staging_path := coalesce(nullif(v_payload ->> 'storage_path', ''), nullif(v_payload ->> 'storagePath', ''));
  IF product_id IS NULL OR staging_path IS NULL THEN
    RAISE EXCEPTION 'Draft has no staged object to promote';
  END IF;
  IF staging_path !~ '^products/[^/\\]+/submissions/[^/\\]+$' OR position('..' IN staging_path) > 0 THEN
    RAISE EXCEPTION 'Staging path is not in the governed layout';
  END IF;
  IF nullif(btrim(coalesce(v_payload ->> 'file_url', v_payload ->> 'fileUrl', '')), '') IS NOT NULL THEN
    RAISE EXCEPTION 'Draft already carries a file_url; refusing to overwrite';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.products p WHERE p.id = product_id) THEN
    RAISE EXCEPTION 'Draft product does not exist';
  END IF;
  -- The folder segment must be this product (id) or its SKU, never another product's staging folder.
  IF split_part(staging_path, '/', 2) NOT IN (
       product_id::text,
       (SELECT p.sku FROM public.products p WHERE p.id = product_id)
     ) THEN
    RAISE EXCEPTION 'Staged object folder does not belong to the draft product';
  END IF;
  -- Provenance: the staged object exists and was uploaded by the draft's submitter.
  SELECT o.owner_id INTO staged_owner
    FROM storage.objects o
   WHERE o.bucket_id = 'product-media-staging' AND o.name = staging_path;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Staged object not found';
  END IF;
  IF staged_owner IS DISTINCT FROM v_draft.submitted_by::text THEN
    RAISE EXCEPTION 'Staged object owner does not match the draft submitter';
  END IF;
  v_ext := lower(substring(staging_path FROM '\.([a-zA-Z0-9]{1,5})$'));
  IF v_ext IS NULL OR v_ext NOT IN ('jpg','jpeg','png','webp','gif','avif','mp4','webm','pdf') THEN
    RAISE EXCEPTION 'Unsupported media extension';
  END IF;
  -- Deterministic per-draft path (PostgreSQL renders uuids lower-case; callers must use this value).
  promoted_path := 'products/' || product_id::text || '/promoted/' || p_draft_id::text || '.' || v_ext;
  RETURN NEXT;
END;
$function$;
REVOKE ALL ON FUNCTION public.catalogue_media_promotion_plan_v1(uuid) FROM PUBLIC, anon, authenticated;

-- Reviewer-callable, read-only preflight so the Edge Function can verify owner and folder BEFORE any
-- service-credential byte copy. Returns the authoritative promoted path.
CREATE OR REPLACE FUNCTION public.catalogue_media_promotion_preflight_v1(p_draft_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v record;
BEGIN
  IF NOT public.is_catalogue_reviewer() THEN
    RAISE EXCEPTION 'Catalogue reviewer permission required';
  END IF;
  SELECT * INTO v FROM public.catalogue_media_promotion_plan_v1(p_draft_id);
  RETURN jsonb_build_object(
    'product_id', v.product_id, 'staging_path', v.staging_path, 'promoted_path', v.promoted_path);
END;
$function$;
REVOKE ALL ON FUNCTION public.catalogue_media_promotion_preflight_v1(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.catalogue_media_promotion_preflight_v1(uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.approve_catalogue_media_with_promotion_v1(
  p_draft_id uuid,
  p_public_url text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_draft public.catalogue_media_submissions%ROWTYPE;
  v_plan record;
  v_expected_suffix text;
  v_url_host text;
  v_request_host text;
BEGIN
  IF NOT public.is_catalogue_reviewer() THEN
    RAISE EXCEPTION 'Catalogue reviewer permission required';
  END IF;

  SELECT * INTO v_draft FROM public.catalogue_media_submissions WHERE id = p_draft_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Draft not found: %', p_draft_id;
  END IF;

  SELECT * INTO v_plan FROM public.catalogue_media_promotion_plan_v1(p_draft_id);

  IF NOT EXISTS (
    SELECT 1 FROM storage.objects o WHERE o.bucket_id = 'product-media' AND o.name = v_plan.promoted_path
  ) THEN
    RAISE EXCEPTION 'Promoted object not found in the approved public bucket';
  END IF;

  v_expected_suffix := '/storage/v1/object/public/product-media/' || v_plan.promoted_path;
  IF p_public_url IS NULL
     OR p_public_url !~ '^https://[a-z0-9-]+\.supabase\.co/'
     OR right(p_public_url, length(v_expected_suffix)) <> v_expected_suffix
     OR position('%' IN p_public_url) > 0 THEN
    RAISE EXCEPTION 'Public URL does not match the promoted object';
  END IF;
  -- Bind the URL to the project that actually served this request. The database holds no project
  -- origin of its own; when the PostgREST gateway supplies the request Host, it must match exactly.
  v_url_host := substring(p_public_url FROM '^https://([^/]+)/');
  BEGIN
    v_request_host := lower(nullif(current_setting('request.headers', true), '')::json ->> 'host');
  EXCEPTION WHEN others THEN
    v_request_host := NULL;
  END;
  IF v_request_host IS NOT NULL AND v_request_host <> lower(v_url_host) THEN
    RAISE EXCEPTION 'Public URL origin does not match this project';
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

  RETURN public.approve_catalogue_draft_internal('catalogue_media_submissions', p_draft_id);
END;
$function$;

REVOKE ALL ON FUNCTION public.approve_catalogue_media_with_promotion_v1(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.approve_catalogue_media_with_promotion_v1(uuid, text) TO authenticated, service_role;
COMMENT ON FUNCTION public.approve_catalogue_media_with_promotion_v1(uuid, text) IS
  'Atomic governed media approval after Edge-side byte promotion: reviewer-only; re-verifies staged-object owner/folder and the promoted object in storage.objects; binds the public URL to this project; swaps the staging reference for file_url; calls the existing approval dispatcher; rolls back entirely on any failure.';
COMMIT;
