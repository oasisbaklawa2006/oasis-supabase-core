-- Core #745 / migration 20261222120000.
-- Local release-readiness rehearsal only. The caller validates a loopback DB URL.
-- Re-introduce real permission drift, apply the actual migration, and roll back.
\set ON_ERROR_STOP on
BEGIN;

-- Prove the fixture starts from the exact catalogue role and permission.
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.roles WHERE role_key = 'catalogue_contributor'
  ) OR NOT EXISTS (
    SELECT 1 FROM public.permissions WHERE permission_key = 'catalogue.bom.submit'
  ) THEN
    RAISE EXCEPTION 'BOM revoke rehearsal missing role or permission';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.role_permission_map rpm
    JOIN public.roles r ON r.id = rpm.role_id
    JOIN public.permissions p ON p.id = rpm.permission_id
    WHERE r.role_key = 'catalogue_contributor'
      AND p.permission_key = 'catalogue.media.submit'
  ) THEN
    RAISE EXCEPTION 'BOM revoke rehearsal missing unrelated media grant';
  END IF;
END $$;

INSERT INTO public.role_permission_map (role_id, permission_id)
SELECT r.id, p.id
FROM public.roles r
CROSS JOIN public.permissions p
WHERE r.role_key = 'catalogue_contributor'
  AND p.permission_key = 'catalogue.bom.submit'
ON CONFLICT (role_id, permission_id) DO NOTHING;

DO $$
BEGIN
  IF (
    SELECT count(*) FROM public.role_permission_map rpm
    JOIN public.roles r ON r.id = rpm.role_id
    JOIN public.permissions p ON p.id = rpm.permission_id
    WHERE r.role_key = 'catalogue_contributor'
      AND p.permission_key = 'catalogue.bom.submit'
  ) <> 1 THEN
    RAISE EXCEPTION 'BOM revoke rehearsal did not seed exactly one stray grant';
  END IF;
END $$;

-- Keep an existing pending BOM draft in the same transaction. Fixture identity
-- follows the established local synthetic-account setup, not a production user.
SET LOCAL session_replication_role = replica;
INSERT INTO auth.users (id, email) VALUES
  ('b5710000-0000-4000-8000-000000000001', 'bom-revoke-rehearsal@test.invalid');
INSERT INTO public.users (id, role, name, is_active) VALUES
  ('b5710000-0000-4000-8000-000000000001', 'catalogue_contributor', 'BOM revoke rehearsal', true);
INSERT INTO public.products (id, name, category, sku, hsn_code, gst_rate, production_department, is_active, visible_in_catalog, is_catalogue_ready, usage_scope) VALUES
  ('b5710000-0000-4000-8000-0000000000a1', 'BOM rehearsal product', 'sweets', 'BOM-REHEARSAL-A', '2106', 5, 'fusion_sweets', true, false, false, 'internal_only'),
  ('b5710000-0000-4000-8000-0000000000a2', 'BOM rehearsal component', 'sweets', 'BOM-REHEARSAL-C', '2106', 5, 'fusion_sweets', true, false, false, 'internal_only');
SET LOCAL session_replication_role = origin;

INSERT INTO public.catalogue_bom_drafts
  (id, source_app, target_table, operation, status, submitted_by, payload)
VALUES
  ('b5710000-0000-4000-8000-0000000000d1', 'catalogue_app', 'product_bom', 'create', 'pending_approval',
   'b5710000-0000-4000-8000-000000000001',
   '{"product_id":"b5710000-0000-4000-8000-0000000000a1","component_product_id":"b5710000-0000-4000-8000-0000000000a2","component_name":"Rehearsal component","quantity_per_unit":1}');

-- Compare every other mapping, the permission catalog, and the actual draft.
-- The expected set explicitly excludes only the stray role/permission pair.
CREATE TEMP TABLE bom_revoke_expected ON COMMIT DROP AS
SELECT
  COALESCE((
    SELECT jsonb_agg(to_jsonb(rpm) ORDER BY to_jsonb(rpm))
    FROM public.role_permission_map rpm
    WHERE NOT EXISTS (
      SELECT 1 FROM public.roles r
      CROSS JOIN public.permissions p
      WHERE r.id = rpm.role_id AND p.id = rpm.permission_id
        AND r.role_key = 'catalogue_contributor'
        AND p.permission_key = 'catalogue.bom.submit'
    )
  ), '[]'::jsonb) AS mappings,
  (SELECT jsonb_agg(to_jsonb(p) ORDER BY to_jsonb(p)) FROM public.permissions p) AS permissions,
  (SELECT to_jsonb(d) FROM public.catalogue_bom_drafts d
   WHERE d.id = 'b5710000-0000-4000-8000-0000000000d1') AS pending_draft;

CREATE FUNCTION pg_temp.assert_bom_revoke_rehearsal() RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  expected record;
BEGIN
  SELECT * INTO STRICT expected FROM pg_temp.bom_revoke_expected;
  IF EXISTS (
    SELECT 1 FROM public.role_permission_map rpm
    JOIN public.roles r ON r.id = rpm.role_id
    JOIN public.permissions p ON p.id = rpm.permission_id
    WHERE r.role_key = 'catalogue_contributor'
      AND p.permission_key = 'catalogue.bom.submit'
  ) THEN
    RAISE EXCEPTION 'BOM revoke rehearsal: actual migration failed to remove stray grant';
  END IF;
  IF expected.mappings IS DISTINCT FROM COALESCE((
    SELECT jsonb_agg(to_jsonb(rpm) ORDER BY to_jsonb(rpm))
    FROM public.role_permission_map rpm
  ), '[]'::jsonb) THEN
    RAISE EXCEPTION 'BOM revoke rehearsal: unrelated role/permission mapping changed';
  END IF;
  IF expected.permissions IS DISTINCT FROM (
    SELECT jsonb_agg(to_jsonb(p) ORDER BY to_jsonb(p)) FROM public.permissions p
  ) THEN
    RAISE EXCEPTION 'BOM revoke rehearsal: permission catalog changed';
  END IF;
  IF expected.pending_draft IS NULL OR expected.pending_draft IS DISTINCT FROM (
    SELECT to_jsonb(d) FROM public.catalogue_bom_drafts d
    WHERE d.id = 'b5710000-0000-4000-8000-0000000000d1'
  ) THEN
    RAISE EXCEPTION 'BOM revoke rehearsal: pending draft was altered or deleted';
  END IF;
END $$;

-- psql runs on the host, unlike the pg_prove container which only mounts tests.
-- Execute the checked-in migration itself; never duplicate its DELETE here.
\ir ../../supabase/migrations/20261222120000_revoke_contributor_bom_submit_v1.sql
SELECT pg_temp.assert_bom_revoke_rehearsal();

-- A second execution must be a no-op for all the same protected records.
\ir ../../supabase/migrations/20261222120000_revoke_contributor_bom_submit_v1.sql
SELECT pg_temp.assert_bom_revoke_rehearsal();

ROLLBACK;
\echo BOM_REVOKE_REHEARSAL_PASS
