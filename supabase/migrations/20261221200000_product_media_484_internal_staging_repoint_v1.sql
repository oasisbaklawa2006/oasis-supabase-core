-- Core #484 S3 (metadata repoint): move two verified internal_only objects off public
-- product-media URLs; quarantine orphan row 13551378 (NoSuchKey — see
-- docs/evidence/CORE_484_S2_STORAGE_COPY_EXCEPTIONS.md). Storage bytes were copied
-- in S2 (human); this migration is SQL-only. No S5 public object deletion.
-- Clean replay: no-op when production fingerprint rows are absent.

-- Orphan quarantine (13551378) requires NULL file_url; apply schema contract on every replay.
ALTER TABLE public.product_media ALTER COLUMN file_url DROP NOT NULL;

CREATE OR REPLACE FUNCTION public.remediate_product_media_484_internal_staging_repoint_v1()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $$
DECLARE
  v_base constant text := 'https://tcxvcatsqqertcnycuop.supabase.co';
  v_id_few constant uuid := '2fa974dd-0aa5-4f78-b78a-8fd67626de16';
  v_id_jpg constant uuid := '63076479-d385-4c9c-8388-d5ddfbe9b8d2';
  v_id_orphan constant uuid := '13551378-3ac9-4a3d-8f43-95dbc29f8c1d';
  v_pub_few constant text :=
    v_base || '/storage/v1/object/public/product-media/products/unassigned/raw/1781471592108-few_baklawa.png';
  v_pub_jpg constant text :=
    v_base || '/storage/v1/object/public/product-media/products/unassigned/raw/1794978474619-image.jpg';
  v_pub_orphan constant text :=
    v_base || '/storage/v1/object/public/product-media/products/unassigned/raw/1794976139392-image.jpg';
  v_stg_few constant text :=
    v_base || '/storage/v1/object/authenticated/product-media-staging/internal/unassigned/1781471592108-few_baklawa.png';
  v_stg_jpg constant text :=
    v_base || '/storage/v1/object/authenticated/product-media-staging/internal/unassigned/1794978474619-image.jpg';
  v_present bigint;
  v_updated integer;
BEGIN
  SELECT count(*)::bigint INTO v_present
  FROM public.product_media pm
  WHERE pm.id IN (v_id_few, v_id_jpg, v_id_orphan);

  IF v_present = 0 THEN
    RETURN;
  END IF;

  IF v_present <> 3 THEN
    RAISE EXCEPTION
      'ABORT #484 repoint: expected 0 or 3 production rows, found %', v_present;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.product_media pm
    WHERE pm.id = v_id_few AND pm.audience = 'internal_only' AND pm.file_url = v_pub_few
  ) AND NOT EXISTS (
    SELECT 1 FROM public.product_media pm
    WHERE pm.id = v_id_few AND pm.audience = 'internal_only' AND pm.file_url = v_stg_few
  ) THEN
    RAISE EXCEPTION 'ABORT #484 repoint: fingerprint mismatch for %', v_id_few;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.product_media pm
    WHERE pm.id = v_id_jpg AND pm.audience = 'internal_only' AND pm.file_url = v_pub_jpg
  ) AND NOT EXISTS (
    SELECT 1 FROM public.product_media pm
    WHERE pm.id = v_id_jpg AND pm.audience = 'internal_only' AND pm.file_url = v_stg_jpg
  ) THEN
    RAISE EXCEPTION 'ABORT #484 repoint: fingerprint mismatch for %', v_id_jpg;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.product_media pm
    WHERE pm.id = v_id_orphan AND pm.audience = 'internal_only' AND pm.file_url = v_pub_orphan
  ) AND NOT EXISTS (
    SELECT 1 FROM public.product_media pm
    WHERE pm.id = v_id_orphan AND pm.audience = 'internal_only' AND pm.file_url IS NULL
  ) THEN
    RAISE EXCEPTION 'ABORT #484 repoint: fingerprint mismatch for orphan %', v_id_orphan;
  END IF;

  UPDATE public.product_media pm
  SET file_url = v_stg_few
  WHERE pm.id = v_id_few
    AND pm.audience = 'internal_only'
    AND pm.file_url = v_pub_few;
  GET DIAGNOSTICS v_updated = ROW_COUNT;
  IF v_updated > 1 THEN
    RAISE EXCEPTION 'ABORT #484 repoint: unexpected update count for %', v_id_few;
  END IF;

  UPDATE public.product_media pm
  SET file_url = v_stg_jpg
  WHERE pm.id = v_id_jpg
    AND pm.audience = 'internal_only'
    AND pm.file_url = v_pub_jpg;
  GET DIAGNOSTICS v_updated = ROW_COUNT;
  IF v_updated > 1 THEN
    RAISE EXCEPTION 'ABORT #484 repoint: unexpected update count for %', v_id_jpg;
  END IF;

  UPDATE public.product_media pm
  SET file_url = NULL
  WHERE pm.id = v_id_orphan
    AND pm.audience = 'internal_only'
    AND pm.file_url = v_pub_orphan;
  GET DIAGNOSTICS v_updated = ROW_COUNT;
  IF v_updated > 1 THEN
    RAISE EXCEPTION 'ABORT #484 repoint: unexpected update count for orphan %', v_id_orphan;
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.product_media pm
    WHERE pm.id IN (v_id_few, v_id_jpg, v_id_orphan)
      AND pm.file_url LIKE '%/storage/v1/object/public/product-media%'
  ) THEN
    RAISE EXCEPTION 'ABORT #484 repoint: a target row still references public product-media';
  END IF;

  IF (
    SELECT count(*)::bigint
    FROM public.product_media pm
    WHERE pm.audience <> 'consumer_catalogue'
      AND pm.file_url LIKE '%/storage/v1/object/public/%'
  ) <> 0 THEN
    RAISE EXCEPTION 'ABORT #484 repoint: non-catalogue media still references a public bucket URL';
  END IF;
END;
$$;

COMMENT ON FUNCTION public.remediate_product_media_484_internal_staging_repoint_v1() IS
  'Core #484: repoint two verified internal_only rows to private staging authenticated URLs; null file_url on storage orphan 13551378. Fail-closed fingerprint; no-op on clean replay.';

REVOKE ALL ON FUNCTION public.remediate_product_media_484_internal_staging_repoint_v1() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.remediate_product_media_484_internal_staging_repoint_v1() TO service_role;

DO $run$
BEGIN
  PERFORM public.remediate_product_media_484_internal_staging_repoint_v1();
END;
$run$;