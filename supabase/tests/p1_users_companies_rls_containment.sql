-- Contract for 20261219193000_p1_users_companies_rls_containment_port.sql
-- Run with pg_prove in a disposable database. All fixtures are rolled back.
\set ON_ERROR_STOP on
BEGIN;
SELECT plan(28);

-- Allows a DELETE rejected by table privileges or filtered by RLS, but never
-- treats an unrelated exception as a successful security check.
CREATE FUNCTION pg_temp.delete_blocked(statement text) RETURNS boolean
LANGUAGE plpgsql SECURITY INVOKER AS $$
DECLARE affected bigint;
BEGIN
  EXECUTE statement;
  GET DIAGNOSTICS affected = ROW_COUNT;
  RETURN affected = 0;
EXCEPTION WHEN insufficient_privilege THEN
  RETURN true;
END;
$$;
GRANT EXECUTE ON FUNCTION pg_temp.delete_blocked(text) TO authenticated;

-- Replay's legacy tables lack the production client INSERT grants. Exercise RLS
-- with those privileges in this rolled-back transaction only.
GRANT INSERT ON public.users, public.companies TO authenticated;

-- Suppress application triggers only while installing synthetic fixtures.
SET LOCAL session_replication_role = replica;
INSERT INTO auth.users (id, email) VALUES
  ('b7320000-0000-4000-8000-000000000001', 'p1-buyer@test.invalid'),
  ('b7320000-0000-4000-8000-000000000002', 'p1-victim@test.invalid'),
  ('b7320000-0000-4000-8000-000000000003', 'p1-newuser@test.invalid'),
  ('b7320000-0000-4000-8000-000000000004', 'p1-admin@test.invalid'),
  ('b7320000-0000-4000-8000-000000000005', 'p1-staff@test.invalid'),
  ('b7320000-0000-4000-8000-000000000006', 'p1-sales@test.invalid');
INSERT INTO public.users
  (id, email, name, role, is_active, is_sales_executive, commission_rate_percentage, invite_status)
VALUES
  ('b7320000-0000-4000-8000-000000000001', 'p1-buyer@test.invalid', 'P1 buyer', 'BUYER', true, false, 2.0, 'active'),
  ('b7320000-0000-4000-8000-000000000002', 'p1-victim@test.invalid', 'P1 victim', 'BUYER', true, false, 2.0, 'active'),
  ('b7320000-0000-4000-8000-000000000004', 'p1-admin@test.invalid', 'P1 admin', 'admin', true, false, 2.0, 'active'),
  ('b7320000-0000-4000-8000-000000000005', 'p1-staff@test.invalid', 'P1 staff', 'finance_head', true, false, 2.0, 'active'),
  ('b7320000-0000-4000-8000-000000000006', 'p1-sales@test.invalid', 'P1 sales', 'sales_executive', true, false, 2.0, 'active');
-- Clean replay's get_user_role reads the canonical role map.
INSERT INTO public.user_role_map (user_id, role_id)
SELECT v.user_id::uuid, r.id
FROM (VALUES
  ('b7320000-0000-4000-8000-000000000004', 'ADMIN'),
  ('b7320000-0000-4000-8000-000000000005', 'FINANCE_HEAD'),
  ('b7320000-0000-4000-8000-000000000006', 'SALES_EXECUTIVE')
) AS v(user_id, role_key)
JOIN public.roles r ON upper(r.role_key) = v.role_key
ON CONFLICT (user_id, role_id) DO NOTHING;
SET LOCAL session_replication_role = origin;

SELECT ok(NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname='public' AND ((tablename='users' AND policyname IN ('OASIS_ADMIN_FULL_CONTROL','Admins can update users','Users update self or admins update all')) OR (tablename='companies' AND policyname='OASIS_AUTH_INSERT_BYPASS'))), 'vulnerable policies removed');
SELECT ok(NOT has_function_privilege('anon','public.users_self_update_authority_unchanged(text,uuid,boolean,boolean,numeric,text,timestamptz)','EXECUTE'), 'anonymous cannot execute helper');
SELECT ok(has_function_privilege('authenticated','public.users_self_update_authority_unchanged(text,uuid,boolean,boolean,numeric,text,timestamptz)','EXECUTE'), 'authenticated can execute helper');
SELECT ok(to_regprocedure('public.users_self_update_authority_unchanged(uuid,text,uuid,boolean,boolean,numeric,text,timestamptz)') IS NULL, 'old target-id overload removed');
RESET ROLE;
SELECT set_config('request.jwt.claim.sub', 'b7320000-0000-4000-8000-000000000001', true);
SELECT set_config('request.jwt.claims', '{"sub":"b7320000-0000-4000-8000-000000000001","role":"authenticated"}', true);
SET LOCAL ROLE authenticated;
WITH changed AS (UPDATE public.users SET is_active=false WHERE id='b7320000-0000-4000-8000-000000000002' RETURNING 1) SELECT is(count(*)::int, 0, 'N1 cannot update another user') FROM changed;
-- Test the policy independently of the pre-existing privilege trigger.
-- The DDL and all fixtures are rolled back with this test transaction.
RESET ROLE;
ALTER TABLE public.users DISABLE TRIGGER trg_protect_user_privilege_fields;
SET LOCAL ROLE authenticated;
SELECT throws_ok($q$UPDATE public.users SET role='SUPER_ADMIN' WHERE id='b7320000-0000-4000-8000-000000000001'$q$, '42501', NULL, 'N2 rejects authority change');
SELECT throws_ok($q$UPDATE public.users SET company_id=gen_random_uuid() WHERE id='b7320000-0000-4000-8000-000000000001'$q$, '42501', NULL, 'N3a rejects authority change');
SELECT throws_ok($q$UPDATE public.users SET is_active=NOT is_active WHERE id='b7320000-0000-4000-8000-000000000001'$q$, '42501', NULL, 'N3b rejects authority change');
SELECT throws_ok($q$UPDATE public.users SET is_sales_executive=(is_sales_executive IS NOT TRUE) WHERE id='b7320000-0000-4000-8000-000000000001'$q$, '42501', NULL, 'N3c rejects authority change');
SELECT throws_ok($q$UPDATE public.users SET commission_rate_percentage=CASE WHEN commission_rate_percentage=99 THEN 98 ELSE 99 END WHERE id='b7320000-0000-4000-8000-000000000001'$q$, '42501', NULL, 'N3d rejects authority change');
SELECT throws_ok($q$UPDATE public.users SET invite_status=CASE WHEN invite_status='accepted' THEN 'active' ELSE 'accepted' END WHERE id='b7320000-0000-4000-8000-000000000001'$q$, '42501', NULL, 'N3e rejects authority change');
SELECT throws_ok($q$UPDATE public.users SET deleted_at=now() WHERE id='b7320000-0000-4000-8000-000000000001'$q$, '42501', NULL, 'N3f rejects authority change');
SELECT ok(pg_temp.delete_blocked($q$DELETE FROM public.users WHERE id='b7320000-0000-4000-8000-000000000001'$q$), 'N4 cannot delete own user');
RESET ROLE;
ALTER TABLE public.users ENABLE TRIGGER trg_protect_user_privilege_fields;
SET LOCAL ROLE authenticated;
SELECT throws_ok($q$INSERT INTO public.companies(business_name) VALUES ('P1 forbidden buyer')$q$, '42501', NULL, 'N5 buyer cannot create company');
RESET ROLE;
SELECT set_config('request.jwt.claim.sub', 'b7320000-0000-4000-8000-000000000006', true);
SELECT set_config('request.jwt.claims', '{"sub":"b7320000-0000-4000-8000-000000000006","role":"authenticated"}', true);
SET LOCAL ROLE authenticated;
SELECT throws_ok($q$INSERT INTO public.companies(business_name) VALUES ('P1 forbidden sales')$q$, '42501', NULL, 'N6 sales cannot create company');
RESET ROLE;
SELECT set_config('request.jwt.claim.sub', 'b7320000-0000-4000-8000-000000000003', true);
SELECT set_config('request.jwt.claims', '{"sub":"b7320000-0000-4000-8000-000000000003","role":"authenticated"}', true);
SET LOCAL ROLE authenticated;
SELECT throws_ok($q$INSERT INTO public.users(id,email,role,company_id) VALUES ('b7320000-0000-4000-8000-000000000003','p1-newuser@test.invalid','PENDING',gen_random_uuid())$q$, '42501', NULL, 'N7 rejects unsafe registration');
SELECT throws_ok($q$INSERT INTO public.users(id,email,role,deleted_at) VALUES ('b7320000-0000-4000-8000-000000000003','p1-newuser@test.invalid','PENDING',now())$q$, '42501', NULL, 'N8 rejects unsafe registration');
SELECT throws_ok($q$INSERT INTO public.users(id,email,role,is_active) VALUES ('b7320000-0000-4000-8000-000000000003','p1-newuser@test.invalid','PENDING',false)$q$, '42501', NULL, 'N9 rejects unsafe registration');
SELECT throws_ok($q$INSERT INTO public.users(id,email,role,is_sales_executive) VALUES ('b7320000-0000-4000-8000-000000000003','p1-newuser@test.invalid','PENDING',true)$q$, '42501', NULL, 'N10 rejects unsafe registration');
SELECT throws_ok($q$INSERT INTO public.users(id,email,role,commission_rate_percentage) VALUES ('b7320000-0000-4000-8000-000000000003','p1-newuser@test.invalid','PENDING',99)$q$, '42501', NULL, 'N11 rejects unsafe registration');
SELECT throws_ok($q$INSERT INTO public.users(id,email,role,invite_status) VALUES ('b7320000-0000-4000-8000-000000000003','p1-newuser@test.invalid','PENDING','accepted')$q$, '42501', NULL, 'N12 rejects unsafe registration');
SELECT lives_ok($q$INSERT INTO public.users(id,email,role) VALUES ('b7320000-0000-4000-8000-000000000003','p1-newuser@test.invalid','PENDING')$q$, 'P1 safe registration succeeds');
SELECT ok((SELECT is_active IS TRUE AND is_sales_executive IS FALSE AND commission_rate_percentage=2 AND invite_status='active' AND company_id IS NULL AND deleted_at IS NULL FROM public.users WHERE id='b7320000-0000-4000-8000-000000000003'), 'P1 defaults remain safe');
RESET ROLE;
SELECT set_config('request.jwt.claim.sub', 'b7320000-0000-4000-8000-000000000001', true);
SELECT set_config('request.jwt.claims', '{"sub":"b7320000-0000-4000-8000-000000000001","role":"authenticated"}', true);
SET LOCAL ROLE authenticated;
WITH changed AS (UPDATE public.users SET has_seen_tutorial=true WHERE id='b7320000-0000-4000-8000-000000000001' RETURNING 1) SELECT is(count(*)::int, 1, 'P2 self-service update succeeds') FROM changed;
WITH changed AS (UPDATE public.users SET role=role WHERE id='b7320000-0000-4000-8000-000000000001' RETURNING 1) SELECT is(count(*)::int, 1, 'P5 unchanged authority succeeds') FROM changed;
RESET ROLE;
SELECT set_config('request.jwt.claim.sub', 'b7320000-0000-4000-8000-000000000004', true);
SELECT set_config('request.jwt.claims', '{"sub":"b7320000-0000-4000-8000-000000000004","role":"authenticated"}', true);
SET LOCAL ROLE authenticated;
SELECT throws_ok($q$UPDATE public.users SET role='PENDING' WHERE id='b7320000-0000-4000-8000-000000000002'$q$,
  'P0001', 'user profile update not permitted', 'P3 direct cross-user writes require governed authority');
RESET ROLE;
ALTER TABLE public.users DISABLE TRIGGER trg_protect_user_privilege_fields;
SET LOCAL ROLE authenticated;
WITH changed AS (UPDATE public.users SET role='PENDING' WHERE id='b7320000-0000-4000-8000-000000000002' RETURNING 1) SELECT is(count(*)::int, 1, 'P3 admin policy permits management with trigger isolated') FROM changed;
RESET ROLE;
ALTER TABLE public.users ENABLE TRIGGER trg_protect_user_privilege_fields;
RESET ROLE;
SELECT set_config('request.jwt.claim.sub', 'b7320000-0000-4000-8000-000000000005', true);
SELECT set_config('request.jwt.claims', '{"sub":"b7320000-0000-4000-8000-000000000005","role":"authenticated"}', true);
SET LOCAL ROLE authenticated;
SELECT lives_ok($q$INSERT INTO public.companies(business_name) VALUES ('P1 authorized staff')$q$, 'P4 staff can create company');
RESET ROLE;
SELECT * FROM finish();
ROLLBACK;

