-- Contract for 20261231080000_staff_authority_role_casing_v1.
BEGIN;
SELECT plan(11);

INSERT INTO auth.users (id, email) VALUES
  ('c0000000-0000-4000-8000-000000000001', 'casing-super@t.test'),
  ('c0000000-0000-4000-8000-000000000002', 'casing-admin@t.test'),
  ('c0000000-0000-4000-8000-000000000003', 'casing-ops@t.test'),
  ('c0000000-0000-4000-8000-000000000004', 'casing-tv@t.test');
SELECT set_config('oasis.staff_authority', 'governed', true);
INSERT INTO public.users (id, email, role, is_active) VALUES
  ('c0000000-0000-4000-8000-000000000001', 'casing-super@t.test', 'SUPER_ADMIN', true),
  ('c0000000-0000-4000-8000-000000000002', 'casing-admin@t.test', 'ADMIN', true),
  ('c0000000-0000-4000-8000-000000000003', 'casing-ops@t.test', 'OPERATIONS_MANAGER', true)
ON CONFLICT (id) DO UPDATE SET role = excluded.role, is_active = true;

SELECT ok(public.can_grant_staff_role('c0000000-0000-4000-8000-000000000001', 'tv_display'),
  'capital SUPER_ADMIN can grant');
SELECT ok(public.can_grant_staff_role('c0000000-0000-4000-8000-000000000002', 'tv_display'),
  'capital ADMIN can grant an ordinary role');
SELECT ok(NOT public.can_grant_staff_role('c0000000-0000-4000-8000-000000000002', 'super_admin'),
  'capital ADMIN cannot grant super_admin');
SELECT ok(NOT public.can_grant_staff_role('c0000000-0000-4000-8000-000000000003', 'tv_display'),
  'operations manager cannot grant');
SELECT lives_ok($$SELECT public.grant_staff_role('c0000000-0000-4000-8000-000000000004',
  'casing-tv@t.test', 'TV', 'tv_display', 'c0000000-0000-4000-8000-000000000001')$$,
  'capital SUPER_ADMIN completes a grant');
SELECT throws_ok($$SELECT public.grant_staff_role('c0000000-0000-4000-8000-000000000004',
  'casing-tv@t.test', 'TV', 'owner', 'c0000000-0000-4000-8000-000000000002')$$,
  '42501', NULL, 'capital ADMIN cannot grant owner');
SELECT set_config('request.jwt.claims', '{"sub":"c0000000-0000-4000-8000-000000000002","role":"authenticated"}', true);
SELECT set_config('request.jwt.claim.sub', 'c0000000-0000-4000-8000-000000000002', true);
SELECT is((public.revoke_staff_user('c0000000-0000-4000-8000-000000000004', 'test')).is_active, false,
  'capital ADMIN can revoke');
SELECT set_config('request.jwt.claims', '{"sub":"c0000000-0000-4000-8000-000000000003","role":"authenticated"}', true);
SELECT set_config('request.jwt.claim.sub', 'c0000000-0000-4000-8000-000000000003', true);
SELECT throws_ok($$SELECT public.revoke_staff_user('c0000000-0000-4000-8000-000000000004', 'test')$$,
  '42501', NULL, 'operations manager cannot revoke');

SELECT ok(NOT has_function_privilege('authenticated', 'public.can_grant_staff_role(uuid, text)', 'EXECUTE'),
  'authenticated cannot call can_grant_staff_role');
SELECT ok(NOT has_function_privilege('authenticated', 'public.grant_staff_role(uuid, text, text, text, uuid, text, text)', 'EXECUTE'),
  'authenticated cannot call grant_staff_role');
SELECT ok(NOT has_function_privilege('anon', 'public.revoke_staff_user(uuid, text)', 'EXECUTE'),
  'anon cannot call revoke_staff_user');

SELECT * FROM finish();
ROLLBACK;
