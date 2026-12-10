BEGIN;

REVOKE DELETE, TRUNCATE, REFERENCES, TRIGGER
  ON TABLE public.ols_central_scan_submissions FROM service_role;

REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER
  ON TABLE public.catalogue_media_promotion_claims_v1 FROM service_role;

-- Named approval entrypoints run as their owner and still check the reviewer's JWT.
REVOKE EXECUTE ON FUNCTION public.approve_catalogue_draft_internal(text, uuid)
  FROM PUBLIC, anon, authenticated;

CREATE FUNCTION public.catalogue_media_has_approved_copy_v1(p_media_id uuid, p_file_url text)
RETURNS boolean
LANGUAGE sql STABLE
SET search_path = ''
AS $function$
  SELECT EXISTS (
    SELECT 1
      FROM public.catalogue_media_submissions approved
      JOIN public.catalogue_media_promotion_claims_v1 c ON c.draft_id = approved.id
      JOIN storage.objects o ON o.bucket_id = 'product-media' AND o.name = c.promoted_path
     WHERE approved.target_record_id = p_media_id
       AND approved.status = 'approved'
       AND c.status = 'approved'
       AND c.copy_confirmed
       AND approved.payload ->> 'file_url' = p_file_url
       AND approved.payload -> 'promotion' ->> 'promoted_path' = c.promoted_path
  );
$function$;

REVOKE ALL ON FUNCTION public.catalogue_media_has_approved_copy_v1(uuid, text)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.enforce_catalogue_media_publication_hold_v1()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_media public.product_media%ROWTYPE;
  v_request_path text;
  v_locked_original_url text;
  v_effective_file_url text;
BEGIN
  IF NEW.status <> 'approved' OR NEW.operation NOT IN ('create', 'update') THEN
    RETURN NEW;
  END IF;

  -- The dispatcher writes the approved master row first. A refusal rolls it back.
  SELECT * INTO v_media FROM public.product_media WHERE id = NEW.target_record_id;
  IF public.catalogue_media_reference_requires_publication_v1(NEW.payload)
     OR public.catalogue_media_reference_requires_publication_v1(
       jsonb_build_object('file_url', v_media.file_url)
     ) THEN
    RAISE EXCEPTION USING ERRCODE = 'P0001',
      MESSAGE = 'Media requires governed publication before approval';
  END IF;

  IF TG_OP = 'UPDATE' AND OLD.status = 'approved' THEN
    RETURN NEW;
  END IF;

  -- Recover the locked original URL from this media row's already-approved,
  -- confirmed copy provenance. The dispatcher has mapped the draft by the time
  -- this trigger runs, so the current row alone cannot distinguish a retained
  -- URL from a replacement.
  SELECT approved.payload ->> 'file_url'
    INTO v_locked_original_url
    FROM public.catalogue_media_submissions approved
    JOIN public.catalogue_media_promotion_claims_v1 c ON c.draft_id = approved.id
    JOIN storage.objects o ON o.bucket_id = 'product-media' AND o.name = c.promoted_path
   WHERE approved.target_record_id = v_media.id
     AND approved.status = 'approved'
     AND c.status = 'approved'
     AND c.copy_confirmed
     AND approved.payload -> 'promotion' ->> 'promoted_path' = c.promoted_path
   ORDER BY approved.reviewed_at DESC NULLS LAST, approved.updated_at DESC
   LIMIT 1;

  v_effective_file_url := coalesce(
    nullif(btrim(NEW.payload ->> 'file_url'), ''),
    nullif(btrim(NEW.payload ->> 'fileUrl'), ''),
    v_locked_original_url,
    v_media.file_url
  );

  -- A proven promoted URL is immutable across metadata edits. Check both
  -- accepted payload spellings independently; a promotion key always requires
  -- a fresh claim, even if its URL happens to match the locked original.
  IF NEW.operation = 'update' AND v_locked_original_url IS NOT NULL THEN
    IF (NEW.payload ? 'file_url'
        AND coalesce(nullif(btrim(NEW.payload ->> 'file_url'), ''), v_locked_original_url)
            IS DISTINCT FROM v_locked_original_url)
       OR (NEW.payload ? 'fileUrl'
        AND coalesce(nullif(btrim(NEW.payload ->> 'fileUrl'), ''), v_locked_original_url)
            IS DISTINCT FROM v_locked_original_url) THEN
      RAISE EXCEPTION USING ERRCODE = 'P0001',
        MESSAGE = 'Approved promoted media URL cannot be replaced by a metadata update';
    END IF;
  END IF;

  -- Legacy durable URLs remain supported. The governed destination namespace
  -- and promotion metadata require a confirmed claim for this exact draft.
  v_request_path := substring(v_media.file_url FROM '(?i)^https?://[^/?#]+([^?#]*)');
  IF NEW.payload ? 'promotion'
     OR v_request_path ~* '^/storage/v1/(object|render/image)/public/product-media/products/[^/]+/promoted/' THEN
    -- Metadata-only edits can explicitly retain the locked URL, but cannot
    -- supply promotion metadata or replace that URL with a different value.
    IF NEW.operation = 'update'
       AND NOT (NEW.payload ? 'promotion')
       AND v_locked_original_url IS NOT NULL
       AND v_effective_file_url = v_locked_original_url
       AND public.catalogue_media_has_approved_copy_v1(v_media.id, v_locked_original_url) THEN
      RETURN NEW;
    END IF;

    IF NOT EXISTS (
      SELECT 1
        FROM public.catalogue_media_promotion_claims_v1 c
        JOIN storage.objects o ON o.bucket_id = 'product-media' AND o.name = c.promoted_path
       WHERE c.draft_id = NEW.id
         AND c.status = 'claimed'
         AND c.copy_confirmed
         AND c.lease_expires_at > clock_timestamp()
         AND c.promoted_path = NEW.payload -> 'promotion' ->> 'promoted_path'
         AND c.promoted_path = substring(v_media.file_url FROM
           '^https://[a-z0-9-]+[.]supabase[.]co/storage/v1/object/public/product-media/(.+)$')
    ) THEN
      RAISE EXCEPTION USING ERRCODE = 'P0001',
        MESSAGE = 'Governed media approval requires a confirmed promotion claim';
    END IF;

    -- The accepted hero becomes the public projection in the same transaction.
    -- Product row locking serializes concurrent approvals for the same product.
    IF v_media.type = 'hero_image' THEN
      UPDATE public.products
         SET hero_image_url = v_media.file_url
       WHERE id = v_media.product_id;
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.enforce_catalogue_media_publication_hold_v1()
  FROM PUBLIC, anon, authenticated;

COMMENT ON FUNCTION public.enforce_catalogue_media_publication_hold_v1() IS
  'Holds private references, requires verified copy evidence for governed media approval, and publishes approved promoted hero images atomically.';

CREATE OR REPLACE FUNCTION public.approve_catalogue_media_submission(draft_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_draft public.catalogue_media_submissions%ROWTYPE;
  v_media public.product_media%ROWTYPE;
  v_result jsonb;
BEGIN
  IF NOT public.is_catalogue_reviewer() THEN
    RAISE EXCEPTION 'Catalogue reviewer permission required';
  END IF;

  SELECT * INTO v_draft FROM public.catalogue_media_submissions
   WHERE id = $1 FOR UPDATE;

  IF v_draft.operation = 'update'
     AND btrim(v_draft.payload ->> 'type') = 'hero_image'
     AND NOT (v_draft.payload ? 'promotion') THEN
    SELECT * INTO v_media FROM public.product_media
     WHERE id = v_draft.target_record_id FOR UPDATE;
    IF v_media.id IS NOT NULL
       AND coalesce(
         nullif(btrim(v_draft.payload ->> 'file_url'), ''),
         nullif(btrim(v_draft.payload ->> 'fileUrl'), ''),
         v_media.file_url
       ) IS DISTINCT FROM v_media.file_url THEN
      v_media := NULL;
    END IF;
    IF v_media.id IS NOT NULL
       AND NOT public.catalogue_media_has_approved_copy_v1(v_media.id, v_media.file_url) THEN
      v_media := NULL;
    END IF;
  END IF;

  v_result := public.approve_catalogue_draft_internal('catalogue_media_submissions', $1);

  -- A proven copy can become the hero through a reviewer-approved type change.
  -- An edit to the metadata of an existing hero does not republish that hero.
  IF v_media.id IS NOT NULL AND v_media.type <> 'hero_image'
     AND public.catalogue_media_has_approved_copy_v1(v_media.id, v_media.file_url) THEN
    UPDATE public.products
       SET hero_image_url = v_media.file_url
     WHERE id = v_media.product_id;
  END IF;

  RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.approve_catalogue_media_submission(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.approve_catalogue_media_submission(uuid)
  TO authenticated, service_role;

COMMIT;
