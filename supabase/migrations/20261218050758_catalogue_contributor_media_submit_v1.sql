-- Grant only media draft submission to the catalogue contributor role.
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

INSERT INTO public.roles (role_key, role_name, is_active)
VALUES ('catalogue_contributor', 'Catalogue Contributor', true)
ON CONFLICT (role_key) DO NOTHING;

INSERT INTO public.permissions (permission_key, module_name, permission_name)
VALUES ('catalogue.media.submit', 'catalogue', 'Submit catalogue media')
ON CONFLICT (permission_key) DO NOTHING;

INSERT INTO public.role_permission_map (role_id, permission_id)
SELECT r.id, p.id
FROM public.roles r
JOIN public.permissions p ON p.permission_key = 'catalogue.media.submit'
WHERE r.role_key = 'catalogue_contributor'
ON CONFLICT (role_id, permission_id) DO NOTHING;
