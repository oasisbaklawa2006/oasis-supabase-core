-- Contract for 20270101160000_disable_remaining_test_logins_v1.
BEGIN;
SELECT plan(6);

INSERT INTO auth.users (id, email, encrypted_password, banned_until) VALUES
  ('d7c31701-0000-4000-8000-000000000001', 'w1c-fin6@smoke.test', 'x', NULL),
  ('d7c31701-0000-4000-8000-000000000002', 'w1c-gate4@smoke.test', 'x', '2100-01-01+00'),
  ('d7c31701-0000-4000-8000-000000000003', 'someone-else@smoke.test', 'x', NULL),
  ('d7c31701-0000-4000-8000-000000000004', 'finance@oasisbaklawa.com', 'x', NULL);
INSERT INTO public.users (id, email, role, is_active)
SELECT id, email, 'SALES_EXECUTIVE', true FROM auth.users WHERE id::text LIKE 'd7c31701-%'
ON CONFLICT (id) DO UPDATE SET is_active = true;
INSERT INTO auth.sessions (id, user_id) VALUES
  (gen_random_uuid(), 'd7c31701-0000-4000-8000-000000000001'),
  (gen_random_uuid(), 'd7c31701-0000-4000-8000-000000000004');

SELECT public.disable_remaining_test_logins_v1();

SELECT ok((SELECT banned_until > now() + interval '99 years' AND banned_until <> 'infinity'
           FROM auth.users WHERE id = 'd7c31701-0000-4000-8000-000000000001'),
  'a listed login is banned with a finite date');
SELECT is((SELECT count(*) FROM public.users WHERE id IN ('d7c31701-0000-4000-8000-000000000001',
           'd7c31701-0000-4000-8000-000000000002') AND is_active), 0::bigint, 'listed profiles are inactive');
SELECT is((SELECT count(*) FROM auth.sessions WHERE user_id = 'd7c31701-0000-4000-8000-000000000001'),
  0::bigint, 'its sessions are ended');
SELECT is((SELECT count(*) FROM auth.users WHERE id IN ('d7c31701-0000-4000-8000-000000000003',
           'd7c31701-0000-4000-8000-000000000004') AND banned_until IS NULL), 2::bigint,
  'unlisted accounts are not banned');
SELECT is((SELECT count(*) FROM auth.sessions WHERE user_id = 'd7c31701-0000-4000-8000-000000000004'),
  1::bigint, 'other sessions stay');
SELECT ok(NOT has_function_privilege('authenticated', 'public.disable_remaining_test_logins_v1()', 'execute')
          AND NOT has_function_privilege('anon', 'public.disable_remaining_test_logins_v1()', 'execute'),
  'no app user can call it');

SELECT * FROM finish();
ROLLBACK;
