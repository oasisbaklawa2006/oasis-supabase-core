-- Buyer App gap BA-03: private storage for complaint photos, and server verification of the references to them.
--
-- Until now a buyer could only type a text reference, because no bucket existed and the server did not check whether
-- a referenced file was real. This migration adds:
--   1. a private bucket, complaint-evidence (10 MB per file; JPEG, PNG, WebP, PDF);
--   2. object policies: an approved buyer uploads under {company_id}/{user_id}/{order_id}/{uuid}.{ext} for an order of
--      their own company; that company and internal staff can read; nobody can overwrite or delete through the API;
--   3. a check on every new commercial complaint, whichever RPC files it, that a file reference names a real object
--      belonging to the same company and order.
--
-- File reference shape: {"kind":"storage_object","bucket_id":"complaint-evidence","object_path":"<path>"}.
-- Plain text references are still accepted, because the released Buyer App sends only those. A text or object that
-- points at the bucket without using the shape above is rejected, so staff can trust that every file reference is real.
-- No existing complaint, bucket or object is changed.

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES (
  'complaint-evidence', 'complaint-evidence', false, 10485760,
  ARRAY['image/jpeg','image/png','image/webp','application/pdf']::text[]
)
ON CONFLICT (id) DO NOTHING;

-- Fail closed if a bucket of this name already exists with weaker settings. Never convert one in place.
DO $guard$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM storage.buckets
    WHERE id = 'complaint-evidence'
      AND name = 'complaint-evidence'
      AND public IS FALSE
      AND file_size_limit = 10485760
      AND allowed_mime_types @> ARRAY['image/jpeg','image/png','image/webp','application/pdf']::text[]
      AND cardinality(allowed_mime_types) = 4
  ) THEN
    RAISE EXCEPTION 'complaint-evidence bucket does not meet its fixed privacy and upload limits';
  END IF;
END;
$guard$;

INSERT INTO public.storage_bucket_contracts (
  bucket_id, classification, owning_application, public_delivery,
  write_authority, path_convention, retention_notes, migration_status
)
VALUES (
  'complaint-evidence', 'private_customer_document', 'Buyer App', false,
  'approved_buyer_own_company_order',
  '{company_id}/{user_id}/{order_id}/{uuid}.{jpg|jpeg|png|webp|pdf}',
  'Evidence for commercial complaints. Signed URLs only; never public. No API overwrite or delete, so evidence stays as filed.',
  'active'
)
ON CONFLICT (bucket_id) DO NOTHING;

-- May the calling buyer create this object? The order must belong to the caller's own company, and one user may store
-- at most 40 files for one order (a claim carries at most 20; the rest allows for retries and a second claim).
CREATE OR REPLACE FUNCTION public.customer_complaint_evidence_uploadable_v1(p_object_name text)
RETURNS boolean
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
  WITH ctx AS (
    SELECT public.customer_buyer_eligible_company_id() AS company_id,
           auth.uid() AS user_id,
           string_to_array(coalesce(p_object_name, ''), '/') AS parts
  )
  SELECT EXISTS (
    SELECT 1
    FROM ctx
    JOIN public.orders o ON o.company_id = ctx.company_id AND o.id::text = ctx.parts[3]
    WHERE ctx.company_id IS NOT NULL
      AND ctx.user_id IS NOT NULL
      AND cardinality(ctx.parts) = 4
      AND ctx.parts[1] = ctx.company_id::text
      AND ctx.parts[2] = ctx.user_id::text
      AND ctx.parts[4] ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}[.](jpg|jpeg|png|webp|pdf)$'
      AND coalesce(o.is_waste, false) IS FALSE
      AND coalesce(o.is_duplicate, false) IS FALSE
      AND (
        SELECT count(*) FROM storage.objects s
        WHERE s.bucket_id = 'complaint-evidence'
          AND s.name LIKE ctx.company_id::text || '/' || ctx.user_id::text || '/' || o.id::text || '/%'
      ) < 40
  );
$function$;

REVOKE ALL ON FUNCTION public.customer_complaint_evidence_uploadable_v1(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.customer_complaint_evidence_uploadable_v1(text) TO authenticated;

COMMENT ON FUNCTION public.customer_complaint_evidence_uploadable_v1(text) IS
  'Storage policy helper: true when the calling approved buyer may upload this complaint-evidence path.';

DROP POLICY IF EXISTS complaint_evidence_buyer_upload_v1 ON storage.objects;
CREATE POLICY complaint_evidence_buyer_upload_v1
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'complaint-evidence'
    AND owner_id = (SELECT auth.uid())::text
    AND public.customer_complaint_evidence_uploadable_v1(name)
  );

DROP POLICY IF EXISTS complaint_evidence_company_or_staff_read_v1 ON storage.objects;
CREATE POLICY complaint_evidence_company_or_staff_read_v1
  ON storage.objects FOR SELECT TO authenticated
  USING (
    bucket_id = 'complaint-evidence'
    AND (
      public.is_internal_staff((SELECT auth.uid()))
      OR (storage.foldername(name))[1] = (SELECT public.customer_buyer_eligible_company_id())::text
    )
  );

-- Verification at the table, so it holds for the buyer bridge, the canonical filing RPC and any later caller.
CREATE OR REPLACE FUNCTION public.verify_complaint_evidence_references_v1()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_ref jsonb;
  v_path text;
BEGIN
  IF jsonb_typeof(NEW.evidence_references) IS DISTINCT FROM 'array' THEN
    RETURN NEW; -- The filing RPC already owns this rule.
  END IF;

  FOR v_ref IN SELECT e.value FROM jsonb_array_elements(NEW.evidence_references) AS e(value) LOOP
    CONTINUE WHEN position('complaint-evidence' IN lower(v_ref::text)) = 0
              AND (jsonb_typeof(v_ref) <> 'object' OR v_ref ->> 'kind' IS DISTINCT FROM 'storage_object');

    v_path := v_ref ->> 'object_path';
    IF jsonb_typeof(v_ref) <> 'object'
       OR v_ref IS DISTINCT FROM jsonb_build_object(
            'kind', 'storage_object', 'bucket_id', 'complaint-evidence', 'object_path', v_path)
       OR split_part(v_path, '/', 1) IS DISTINCT FROM NEW.company_id::text
       OR split_part(v_path, '/', 3) IS DISTINCT FROM NEW.order_id::text
       OR NOT EXISTS (
            SELECT 1 FROM storage.objects s
            WHERE s.bucket_id = 'complaint-evidence' AND s.name = v_path
          ) THEN
      RAISE EXCEPTION 'COMPLAINT_EVIDENCE_FILE_INVALID' USING ERRCODE = '22023';
    END IF;
  END LOOP;

  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.verify_complaint_evidence_references_v1() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_commercial_complaints_verify_evidence ON public.commercial_complaints;
CREATE TRIGGER trg_commercial_complaints_verify_evidence
  BEFORE INSERT ON public.commercial_complaints
  FOR EACH ROW EXECUTE FUNCTION public.verify_complaint_evidence_references_v1();
