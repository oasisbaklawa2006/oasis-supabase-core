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
-- No bucket, policy, existing row or existing function is changed. Forward-only.
BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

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
  v_payload jsonb;
  v_product_id uuid;
  v_staging_path text;
  v_ext text;
  v_promoted_path text;
  v_expected_suffix text;
  v_staged_owner text;
BEGIN
  IF NOT public.is_catalogue_reviewer() THEN
    RAISE EXCEPTION 'Catalogue reviewer permission required';
  END IF;

  SELECT * INTO v_draft FROM public.catalogue_media_submissions WHERE id = p_draft_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Draft not found: %', p_draft_id;
  END IF;
  IF v_draft.status <> 'pending_approval' OR v_draft.operation <> 'create' THEN
    RAISE EXCEPTION 'Only pending_approval create drafts can be promoted';
  END IF;

  v_payload := v_draft.payload;
  v_product_id := nullif(v_payload ->> 'product_id', '')::uuid;
  v_staging_path := coalesce(nullif(v_payload ->> 'storage_path', ''), nullif(v_payload ->> 'storagePath', ''));
  IF v_product_id IS NULL OR v_staging_path IS NULL THEN
    RAISE EXCEPTION 'Draft has no staged object to promote';
  END IF;
  IF v_staging_path !~ '^products/[^/\\]+/submissions/[^/\\]+$' OR position('..' IN v_staging_path) > 0 THEN
    RAISE EXCEPTION 'Staging path is not in the governed layout';
  END IF;
  IF nullif(btrim(coalesce(v_payload ->> 'file_url', v_payload ->> 'fileUrl', '')), '') IS NOT NULL THEN
    RAISE EXCEPTION 'Draft already carries a file_url; refusing to overwrite';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.products p WHERE p.id = v_product_id) THEN
    RAISE EXCEPTION 'Draft product does not exist';
  END IF;

  -- The folder segment must be this product (id) or its SKU, never another product's staging folder.
  IF split_part(v_staging_path, '/', 2) NOT IN (
       v_product_id::text,
       (SELECT p.sku FROM public.products p WHERE p.id = v_product_id)
     ) THEN
    RAISE EXCEPTION 'Staged object folder does not belong to the draft product';
  END IF;

  -- Provenance: the staged object exists and was uploaded by the draft's submitter.
  SELECT o.owner_id INTO v_staged_owner
    FROM storage.objects o
   WHERE o.bucket_id = 'product-media-staging' AND o.name = v_staging_path;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Staged object not found';
  END IF;
  IF v_staged_owner IS DISTINCT FROM v_draft.submitted_by::text THEN
    RAISE EXCEPTION 'Staged object owner does not match the draft submitter';
  END IF;

  -- Deterministic promoted path: one object per draft, so a replay addresses the same object.
  v_ext := lower(substring(v_staging_path FROM '\.([a-zA-Z0-9]{1,5})$'));
  IF v_ext IS NULL OR v_ext NOT IN ('jpg','jpeg','png','webp','gif','avif','mp4','webm','pdf') THEN
    RAISE EXCEPTION 'Unsupported media extension';
  END IF;
  v_promoted_path := 'products/' || v_product_id::text || '/promoted/' || p_draft_id::text || '.' || v_ext;
  IF NOT EXISTS (
    SELECT 1 FROM storage.objects o WHERE o.bucket_id = 'product-media' AND o.name = v_promoted_path
  ) THEN
    RAISE EXCEPTION 'Promoted object not found in the approved public bucket';
  END IF;

  v_expected_suffix := '/storage/v1/object/public/product-media/' || v_promoted_path;
  IF p_public_url IS NULL
     OR p_public_url !~ '^https://[a-z0-9-]+\.supabase\.co/'
     OR right(p_public_url, length(v_expected_suffix)) <> v_expected_suffix
     OR position('%' IN p_public_url) > 0 THEN
    RAISE EXCEPTION 'Public URL does not match the promoted object';
  END IF;

  UPDATE public.catalogue_media_submissions
     SET payload = (v_payload - 'storage_path' - 'storagePath' - 'bucket_id' - 'storage_bucket' - 'fileUrl')
           || jsonb_build_object(
                'file_url', p_public_url,
                'promotion', jsonb_build_object(
                  'source_bucket', 'product-media-staging',
                  'source_path', v_staging_path,
                  'source_owner', v_staged_owner,
                  'promoted_path', v_promoted_path,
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
  'Atomic governed media approval after Edge-side byte promotion: reviewer-only; verifies staged-object owner and promoted object in storage.objects; swaps staging reference for the public file_url; calls the existing approval dispatcher; rolls back entirely on any failure.';
COMMIT;
