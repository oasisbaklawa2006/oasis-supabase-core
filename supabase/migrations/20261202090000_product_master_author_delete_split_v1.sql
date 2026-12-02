-- Product Master: governed non-admin data-entry authors + DELETE separated from create/edit.
--
-- Contract (forward-only; no data mutation, no grants to anyone):
--   * public.can_write_product_master() is EXTENDED, not replaced by is_internal_staff().
--     Existing eligibility is byte-for-byte preserved:
--       active admin | super_admin, or individually listed legacy SUPER_ADMIN (product_master_authors).
--     NEW branch: an active, non-deleted user whose role is in the fixed allowlist
--       ('product_manager','catalogue_contributor') AND who is individually listed, unrevoked, in
--       public.product_master_authors. Role alone never grants authoring; this migration lists NOBODY.
--       The owner adds individuals through a separate reviewed migration.
--   * NEW public.can_delete_product_master() = the PRE-EXISTING can_write_product_master() predicate
--     (admin | super_admin | listed legacy SUPER_ADMIN). New data-entry authors can never satisfy it.
--   * product_media and product_variants DELETE policies and the product-media-staging Storage DELETE
--     policy move from can_write_product_master() to can_delete_product_master(), so extending authoring
--     cannot extend deletion. products DELETE stays on public.is_admin() (unchanged).
--   * Governed publication, draft approval, pricing and is_admin() are untouched.
--
-- Behaviour note: existing authorised holders keep exactly their current create/edit/delete rights.
--
-- ROLLBACK (protected migration only): restore the three DELETE policies to can_write_product_master(),
-- restore the previous function body (see 20261101010000), then drop can_delete_product_master().
BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

CREATE OR REPLACE FUNCTION public.can_delete_product_master()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT EXISTS (
    SELECT 1
    FROM public.users AS u
    WHERE u.id = auth.uid()
      AND u.is_active IS TRUE
      AND (
        u.role IN ('admin', 'super_admin')
        OR (
          u.role = 'SUPER_ADMIN'
          AND u.deleted_at IS NULL
          AND EXISTS (
            SELECT 1 FROM public.product_master_authors AS a
            WHERE a.user_id = u.id AND a.revoked_at IS NULL
          )
        )
      )
  );
$function$;
REVOKE ALL ON FUNCTION public.can_delete_product_master() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_delete_product_master() TO authenticated, service_role;
COMMENT ON FUNCTION public.can_delete_product_master() IS
  'Product Master hard-delete authority: active admin/super_admin or individually listed legacy SUPER_ADMIN. Governed data-entry authors can never delete.';

CREATE OR REPLACE FUNCTION public.can_write_product_master()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT EXISTS (
    SELECT 1
    FROM public.users AS u
    WHERE u.id = auth.uid()
      AND u.is_active IS TRUE
      AND (
        u.role IN ('admin', 'super_admin')
        OR (
          u.role = 'SUPER_ADMIN'
          AND u.deleted_at IS NULL
          AND EXISTS (
            SELECT 1 FROM public.product_master_authors AS a
            WHERE a.user_id = u.id AND a.revoked_at IS NULL
          )
        )
        OR (
          u.role IN ('product_manager', 'catalogue_contributor')
          AND u.deleted_at IS NULL
          AND EXISTS (
            SELECT 1 FROM public.product_master_authors AS a
            WHERE a.user_id = u.id AND a.revoked_at IS NULL
          )
        )
      )
  );
$function$;
COMMENT ON FUNCTION public.can_write_product_master() IS
  'Product Master create/edit authority: active admin/super_admin, individually listed legacy SUPER_ADMIN, or an individually listed (product_master_authors, unrevoked) product_manager / catalogue_contributor. Role alone never grants authoring. Deletion is separate: can_delete_product_master().';

ALTER POLICY "Admins delete product media"
  ON public.product_media
  USING (public.can_delete_product_master());

ALTER POLICY "Admins delete product variants"
  ON public.product_variants
  USING (public.can_delete_product_master());

-- Staging objects: reviewers or deleters may remove; create/edit authors may not delete others' uploads.
DROP POLICY IF EXISTS studio_staging_delete_reviewer_v1 ON storage.objects;
CREATE POLICY studio_staging_delete_reviewer_v1
  ON storage.objects FOR DELETE TO authenticated
  USING (
    bucket_id = 'product-media-staging'
    AND auth.uid() IS NOT NULL
    AND EXISTS (
      SELECT 1 FROM public.users u
      WHERE u.id = auth.uid()
        AND u.is_active IS TRUE
        AND u.deleted_at IS NULL
    )
    AND (
      public.is_catalogue_reviewer()
      OR public.can_delete_product_master()
    )
  );

COMMIT;
