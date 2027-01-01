-- AI Studio photo library: upload photos with no product, organise them, attach later.
--
-- A library photo is private working material. Attaching one to a product copies it into the
-- existing private staging layout under the attaching person's own name and submits the usual
-- media draft, so review, promotion and publication are unchanged by this migration.
-- Forward-only and additive: no existing table, bucket, object or policy is modified.
BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

-- The same people who may stage a product photo today: product deleters (admins), listed product
-- authors, catalogue reviewers and media submitters. Spelled out here because the product-master
-- write authority is deliberately wired to its product policies only.
CREATE FUNCTION public.can_use_media_library_v1()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
  SELECT EXISTS (
    SELECT 1 FROM public.users u
     WHERE u.id = auth.uid() AND u.is_active IS TRUE AND u.deleted_at IS NULL
  ) AND (
    public.can_delete_product_master()
    OR public.is_catalogue_reviewer()
    OR public.has_catalogue_permission('catalogue.media.submit')
    OR EXISTS (
      SELECT 1
        FROM public.users u
        JOIN public.product_master_authors a ON a.user_id = u.id AND a.revoked_at IS NULL
       WHERE u.id = auth.uid() AND u.role IN ('product_manager', 'catalogue_contributor')
    )
  );
$function$;
REVOKE ALL ON FUNCTION public.can_use_media_library_v1() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_use_media_library_v1() TO authenticated, service_role;

CREATE TABLE public.media_library_folders (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name text NOT NULL CHECK (name = btrim(name) AND char_length(name) BETWEEN 1 AND 80),
  created_by uuid NOT NULL DEFAULT auth.uid(),
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX media_library_folders_name_key ON public.media_library_folders (lower(name));

CREATE TABLE public.media_library_assets (
  id uuid PRIMARY KEY,
  folder_id uuid REFERENCES public.media_library_folders (id) ON DELETE SET NULL,
  title text NOT NULL CHECK (char_length(btrim(title)) BETWEEN 1 AND 200),
  labels text[] NOT NULL DEFAULT '{}' CHECK (cardinality(labels) <= 30),
  -- The untouched upload and the light copy that is shown and attached.
  original_path text NOT NULL UNIQUE,
  file_path text NOT NULL UNIQUE,
  mime_type text NOT NULL,
  width integer CHECK (width > 0),
  height integer CHECK (height > 0),
  bytes bigint NOT NULL CHECK (bytes > 0),
  original_bytes bigint NOT NULL CHECK (original_bytes > 0),
  content_sha256 text NOT NULL CHECK (content_sha256 ~ '^[0-9a-f]{64}$'),
  derived_from uuid REFERENCES public.media_library_assets (id) ON DELETE SET NULL,
  created_by uuid NOT NULL DEFAULT auth.uid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  archived_at timestamptz,
  CONSTRAINT media_library_assets_paths_check CHECK (
    split_part(original_path, '/', 1) = 'library' AND split_part(original_path, '/', 2) = id::text
    AND split_part(file_path, '/', 1) = 'library' AND split_part(file_path, '/', 2) = id::text
  )
);
CREATE INDEX media_library_assets_created_idx ON public.media_library_assets (created_at DESC);
CREATE INDEX media_library_assets_folder_idx ON public.media_library_assets (folder_id);
CREATE INDEX media_library_assets_sha_idx ON public.media_library_assets (content_sha256);

-- Where a library photo has been sent. The approval state stays on the media draft.
CREATE TABLE public.media_library_uses (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  asset_id uuid NOT NULL REFERENCES public.media_library_assets (id) ON DELETE CASCADE,
  product_id uuid NOT NULL REFERENCES public.products (id) ON DELETE CASCADE,
  draft_id uuid REFERENCES public.catalogue_media_submissions (id) ON DELETE SET NULL,
  media_type text NOT NULL CHECK (char_length(media_type) BETWEEN 1 AND 40),
  created_by uuid NOT NULL DEFAULT auth.uid(),
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX media_library_uses_asset_idx ON public.media_library_uses (asset_id);

-- Anyone in the library may organise; only the uploader or a reviewer / product author archives.
CREATE FUNCTION public.media_library_assets_guard_v1()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $function$
BEGIN
  IF NEW.archived_at IS DISTINCT FROM OLD.archived_at
     AND OLD.created_by IS DISTINCT FROM auth.uid()
     AND NOT (public.is_catalogue_reviewer() OR public.can_delete_product_master()) THEN
    RAISE EXCEPTION 'Only the uploader or a reviewer can remove this photo' USING ERRCODE = '42501';
  END IF;
  NEW.updated_at := now();
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.media_library_assets_guard_v1() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER trg_media_library_assets_guard_v1
  BEFORE UPDATE ON public.media_library_assets
  FOR EACH ROW EXECUTE FUNCTION public.media_library_assets_guard_v1();

ALTER TABLE public.media_library_folders ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.media_library_assets ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.media_library_uses ENABLE ROW LEVEL SECURITY;

-- Default privileges would hand these to anon; take everything back, then grant by column.
REVOKE ALL ON public.media_library_folders, public.media_library_assets, public.media_library_uses
  FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, DELETE ON public.media_library_folders TO authenticated;
GRANT UPDATE (name) ON public.media_library_folders TO authenticated;
GRANT SELECT, INSERT ON public.media_library_assets TO authenticated;
GRANT UPDATE (folder_id, title, labels, archived_at) ON public.media_library_assets TO authenticated;
GRANT SELECT, INSERT ON public.media_library_uses TO authenticated;
GRANT ALL ON public.media_library_folders, public.media_library_assets, public.media_library_uses
  TO service_role;

CREATE POLICY media_library_folders_use_v1 ON public.media_library_folders
  FOR ALL TO authenticated
  USING (public.can_use_media_library_v1())
  WITH CHECK (public.can_use_media_library_v1());

CREATE POLICY media_library_assets_read_v1 ON public.media_library_assets
  FOR SELECT TO authenticated USING (public.can_use_media_library_v1());
CREATE POLICY media_library_assets_insert_v1 ON public.media_library_assets
  FOR INSERT TO authenticated
  WITH CHECK (public.can_use_media_library_v1() AND created_by = auth.uid() AND archived_at IS NULL);
CREATE POLICY media_library_assets_update_v1 ON public.media_library_assets
  FOR UPDATE TO authenticated
  USING (public.can_use_media_library_v1())
  WITH CHECK (public.can_use_media_library_v1());

CREATE POLICY media_library_uses_read_v1 ON public.media_library_uses
  FOR SELECT TO authenticated USING (public.can_use_media_library_v1());
CREATE POLICY media_library_uses_insert_v1 ON public.media_library_uses
  FOR INSERT TO authenticated
  WITH CHECK (public.can_use_media_library_v1() AND created_by = auth.uid());

-- Private bucket: library photos are never public. Publication goes through the media draft.
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES (
  'media-library', 'media-library', false, 52428800,
  ARRAY['image/jpeg','image/png','image/webp','image/gif','image/avif','video/mp4','video/webm']::text[]
)
ON CONFLICT (id) DO NOTHING;

DO $guard$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM storage.buckets
     WHERE id = 'media-library' AND public IS FALSE AND file_size_limit = 52428800
  ) THEN
    RAISE EXCEPTION 'media-library bucket does not meet its privacy and size limits';
  END IF;
END;
$guard$;

INSERT INTO public.storage_bucket_contracts (
  bucket_id, classification, owning_application, public_delivery,
  write_authority, path_convention, retention_notes, migration_status
)
VALUES (
  'media-library', 'private_internal', 'AI Studio', false,
  'governed_product_author_or_catalogue_media_submit',
  'library/{asset_id}/{original|file}.{ext}',
  'Private photo library. Originals are kept. Nothing here is published; attaching a photo to a product copies it into product-media-staging for review.',
  'active'
)
ON CONFLICT (bucket_id) DO NOTHING;

CREATE POLICY media_library_upload_v1 ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'media-library'
    AND public.can_use_media_library_v1()
    AND owner_id = auth.uid()::text
    AND cardinality(storage.foldername(name)) = 2
    AND (storage.foldername(name))[1] = 'library'
    AND NULLIF(storage.filename(name), '') IS NOT NULL
  );

CREATE POLICY media_library_read_v1 ON storage.objects
  FOR SELECT TO authenticated
  USING (bucket_id = 'media-library' AND public.can_use_media_library_v1());

-- Only to tidy up one's own upload that never became a library record.
CREATE POLICY media_library_delete_orphan_v1 ON storage.objects
  FOR DELETE TO authenticated
  USING (
    bucket_id = 'media-library'
    AND public.can_use_media_library_v1()
    AND owner_id = auth.uid()::text
    AND NOT EXISTS (
      SELECT 1 FROM public.media_library_assets a
       WHERE a.original_path = storage.objects.name OR a.file_path = storage.objects.name
    )
  );

COMMIT;
