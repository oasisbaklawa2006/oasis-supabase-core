-- Core #745: catalogue_contributor must never hold catalogue.bom.submit (media.submit only).
-- Idempotent on replay: removes stray QA/legacy grants without touching other roles.
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

INSERT INTO public.permissions (permission_key, module_name, permission_name)
VALUES ('catalogue.bom.submit', 'catalogue', 'Submit catalogue BOM drafts')
ON CONFLICT (permission_key) DO NOTHING;

DELETE FROM public.role_permission_map rpm
USING public.roles r, public.permissions p
WHERE rpm.role_id = r.id
  AND rpm.permission_id = p.id
  AND r.role_key = 'catalogue_contributor'
  AND p.permission_key = 'catalogue.bom.submit';