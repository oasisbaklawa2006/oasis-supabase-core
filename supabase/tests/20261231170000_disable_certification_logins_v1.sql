-- Contract for 20261231170000_disable_certification_logins_v1.
BEGIN;
SELECT plan(7);

INSERT INTO auth.users (id, email, encrypted_password, banned_until) VALUES
  ('d7c31700-0000-4000-8000-000000000001', 'step1-cert-1-ab-sales@example.invalid', 'x', NULL),
  ('d7c31700-0000-4000-8000-000000000002', 'step1-cert-1-ab-gate@example.invalid', 'x', '2100-01-01+00'),
  ('d7c31700-0000-4000-8000-000000000003', 'person@example.com', 'x', NULL),
  ('d7c31700-0000-4000-8000-000000000004', 'step1-cert-1@oasisbaklawa.com', 'x', NULL);
INSERT INTO public.users (id, email, role, is_active)
SELECT id, email, 'SALES_EXECUTIVE', true FROM auth.users WHERE id::text LIKE 'd7c31700-%'
ON CONFLICT (id) DO UPDATE SET is_active = true;
INSERT INTO auth.sessions (id, user_id) VALUES
  (gen_random_uuid(), 'd7c31700-0000-4000-8000-000000000001'),
  (gen_random_uuid(), 'd7c31700-0000-4000-8000-000000000003');

SELECT public.disable_certification_logins_v1();

SELECT ok((SELECT banned_until > now() + interval '99 years' AND banned_until <> 'infinity'
           FROM auth.users WHERE id = 'd7c31700-0000-4000-8000-000000000001'),
  'a certification login is banned with a finite date');
SELECT is((SELECT banned_until FROM auth.users WHERE id = 'd7c31700-0000-4000-8000-000000000002'),
  '2100-01-01+00'::timestamptz, 'an existing ban is left as it was');
SELECT is((SELECT count(*) FROM public.users WHERE id::text LIKE 'd7c31700-%' AND is_active
           AND email LIKE '%@example.invalid'), 0::bigint, 'its profile is inactive');
SELECT is((SELECT count(*) FROM auth.sessions WHERE user_id = 'd7c31700-0000-4000-8000-000000000001'),
  0::bigint, 'its sessions are ended');
SELECT is((SELECT count(*) FROM auth.users WHERE id IN ('d7c31700-0000-4000-8000-000000000003',
           'd7c31700-0000-4000-8000-000000000004') AND banned_until IS NULL), 2::bigint,
  'other accounts are not banned');
SELECT is((SELECT count(*) FROM auth.sessions WHERE user_id = 'd7c31700-0000-4000-8000-000000000003'),
  1::bigint, 'other sessions stay');

SELECT ok(NOT has_function_privilege('authenticated', 'public.disable_certification_logins_v1()', 'execute')
          AND NOT has_function_privilege('anon', 'public.disable_certification_logins_v1()', 'execute'),
  'no app user can call it');

SELECT * FROM finish();
ROLLBACK;
