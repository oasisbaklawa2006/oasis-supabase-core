\set ON_ERROR_STOP on
-- Disposable test database only. Synthetic schema matching the relevant
-- column/constraint shapes observed read-only in Genie QA; not full replay.
DO $$ BEGIN
  IF current_database() <> 'trace_eng03_fixture' THEN
    RAISE EXCEPTION 'DISPOSABLE_FIXTURE_DATABASE_REQUIRED';
  END IF;
END $$;
CREATE ROLE anon NOLOGIN;
CREATE ROLE authenticated NOLOGIN;
CREATE ROLE service_role NOLOGIN;
CREATE SCHEMA auth;
CREATE SCHEMA extensions;
CREATE EXTENSION pgcrypto WITH SCHEMA extensions;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS
$$ SELECT nullif(current_setting('request.jwt.claim.sub',true),'')::uuid $$;
CREATE TABLE public.users(id uuid PRIMARY KEY,is_active boolean,role text);
CREATE TABLE public.orders(id uuid PRIMARY KEY,order_number text NOT NULL);
CREATE TABLE public.ols_scan_history(id uuid PRIMARY KEY,scan_value text,scan_context text,
 user_id uuid,result text,metadata jsonb,created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.operational_scan_records(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 scan_type text NOT NULL,verification_type text NOT NULL,entity_type text NOT NULL,entity_id uuid NOT NULL,
 order_id uuid,barcode_value text NOT NULL,expected_barcode text,verification_status text NOT NULL,
 scan_source text NOT NULL,actor_id uuid,actor_role text,correlation_id text NOT NULL,
 idempotency_key text UNIQUE,metadata jsonb NOT NULL DEFAULT '{}',created_at timestamptz NOT NULL DEFAULT now(),
 CHECK (scan_type IN ('carton','dispatch_gate')),CHECK (verification_type IN ('identity_match','gate_check')),
 CHECK (verification_status IN ('verified','scanned')));
CREATE TABLE public.ols_trace_mutation_receipts(id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 idempotency_key text NOT NULL UNIQUE,operation text NOT NULL,payload_fingerprint text NOT NULL,
 response jsonb NOT NULL,actor_id uuid NOT NULL,created_at timestamptz NOT NULL DEFAULT now());
-- Role helpers are explicit fixtures, not certification of actual Core RBAC.
CREATE FUNCTION public.is_internal_staff(p_id uuid) RETURNS boolean LANGUAGE sql STABLE AS
$$ SELECT EXISTS(SELECT 1 FROM public.users WHERE id=p_id AND role IN ('dispatch','gate')) $$;
CREATE FUNCTION public.get_user_role(p_id uuid) RETURNS text LANGUAGE sql STABLE AS
$$ SELECT role FROM public.users WHERE id=p_id $$;
CREATE FUNCTION public.trace_assert_role_v1(p_action text) RETURNS void LANGUAGE plpgsql AS
$$ BEGIN IF p_action <> 'dispatch' OR public.get_user_role(auth.uid()) IS DISTINCT FROM 'dispatch' THEN
 RAISE EXCEPTION 'NOT_AUTHORIZED' USING ERRCODE='42501'; END IF; END $$;
CREATE FUNCTION public.assert_order_transition_role(p_action text) RETURNS void LANGUAGE plpgsql AS
$$ BEGIN IF p_action <> 'gate_release' OR public.get_user_role(auth.uid()) IS DISTINCT FROM 'gate' THEN
 RAISE EXCEPTION 'INDEPENDENT_GATE_AUTHORITY_REQUIRED' USING ERRCODE='42501'; END IF; END $$;
INSERT INTO public.users VALUES
 ('10000000-0000-4000-8000-000000000001',true,'dispatch'),
 ('10000000-0000-4000-8000-000000000002',true,'gate'),
 ('10000000-0000-4000-8000-000000000003',true,'dispatch'),
 ('10000000-0000-4000-8000-000000000004',false,'dispatch'),
 ('10000000-0000-4000-8000-000000000005',true,'buyer');
INSERT INTO public.orders VALUES
 ('20000000-0000-4000-8000-000000000001','SO-2026-0001'),
 ('20000000-0000-4000-8000-000000000002','SO-2026-0002'),
 ('20000000-0000-4000-8000-000000000003','SO-2026-0003'),
 ('20000000-0000-4000-8000-000000000004','SO-2026-0004');
\ir trace-central-submission-candidate.sql
CREATE FUNCTION public.fixture_payload(p_number integer,p_type text DEFAULT 'carton') RETURNS jsonb
LANGUAGE sql IMMUTABLE AS $$
 SELECT jsonb_build_object('contract_version','1.0','source_app','barcode_app',
 'order_id','20000000-0000-4000-8000-'||lpad(p_number::text,12,'0'),
 'order_number','SO-2026-'||lpad(p_number::text,4,'0'),'scan_type',p_type,
 'verification_type',CASE p_type WHEN 'carton' THEN 'identity_match' ELSE 'gate_check' END,
 'entity_type','order','barcode_value','CTN-SO-2026-'||lpad(p_number::text,4,'0'),
 'expected_barcode','CTN-SO-2026-'||lpad(p_number::text,4,'0'),'verification_status','verified',
 'scan_source',CASE p_type WHEN 'carton' THEN 'barcode_app_carton_scan' ELSE 'barcode_app_gate_scan' END)
$$;
CREATE FUNCTION public.fixture_key(p_number integer,p_type text DEFAULT 'carton') RETURNS text
LANGUAGE sql IMMUTABLE AS $$
 SELECT 'barcode_app|'||p_type||'|CTN-SO-2026-'||lpad(p_number::text,4,'0')||
 '|20000000-0000-4000-8000-'||lpad(p_number::text,12,'0')
$$;
CREATE FUNCTION public.fixture_assert(p_ok boolean,p_message text) RETURNS void
LANGUAGE plpgsql AS $$ BEGIN IF p_ok IS DISTINCT FROM true THEN RAISE EXCEPTION 'ASSERTION_FAILED: %',p_message; END IF; END $$;
CREATE FUNCTION public.fixture_expect_error(p_command text,p_state text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
 BEGIN
  EXECUTE p_command;
 EXCEPTION WHEN OTHERS THEN
  IF SQLSTATE=p_state THEN RETURN; END IF;
  RAISE;
 END;
 RAISE EXCEPTION 'EXPECTED_ERROR_MISSING: %',p_state;
END $$;
SELECT public.fixture_assert(NOT has_function_privilege('anon','public.trace_submit_order_scan_candidate_v1(text,jsonb,uuid)','EXECUTE'),'anon denied');
SELECT public.fixture_assert(NOT has_function_privilege('service_role','public.trace_submit_order_scan_candidate_v1(text,jsonb,uuid)','EXECUTE'),'service role denied');
SELECT public.fixture_assert(has_function_privilege('authenticated','public.trace_submit_order_scan_candidate_v1(text,jsonb,uuid)','EXECUTE'),'authenticated allowed to call, subject to role checks');
SET ROLE authenticated;
SELECT public.fixture_expect_error('SELECT public.trace_submit_order_scan_candidate_v1(public.fixture_key(1),public.fixture_payload(1))','42501');
SELECT set_config('request.jwt.claim.sub','10000000-0000-4000-8000-000000000005',false);
SELECT public.fixture_expect_error('SELECT public.trace_submit_order_scan_candidate_v1(public.fixture_key(1),public.fixture_payload(1))','42501');
SELECT set_config('request.jwt.claim.sub','10000000-0000-4000-8000-000000000004',false);
SELECT public.fixture_expect_error('SELECT public.trace_submit_order_scan_candidate_v1(public.fixture_key(1),public.fixture_payload(1))','42501');
SELECT set_config('request.jwt.claim.sub','10000000-0000-4000-8000-000000000001',false);
SELECT public.fixture_expect_error('SELECT public.trace_submit_order_scan_candidate_v1(public.fixture_key(1,''dispatch_gate''),public.fixture_payload(1,''dispatch_gate''))','42501');
SELECT public.fixture_expect_error('SELECT public.trace_submit_order_scan_candidate_v1(''bad'',public.fixture_payload(1))','22023');
SELECT public.fixture_expect_error('SELECT public.trace_submit_order_scan_candidate_v1(public.fixture_key(1),public.fixture_payload(1)||''{"entity_type":"b2b_dispatch_carton"}''::jsonb)','22023');
SELECT public.fixture_expect_error('SELECT public.trace_submit_order_scan_candidate_v1(public.fixture_key(1),public.fixture_payload(1)||''{"barcode_value":"WRONG"}''::jsonb)','22023');
SELECT public.fixture_expect_error('SELECT public.trace_submit_order_scan_candidate_v1(public.fixture_key(1),public.fixture_payload(1),''99999999-0000-4000-8000-000000000001'')','22023');
SELECT public.fixture_assert((public.trace_submit_order_scan_candidate_v1(public.fixture_key(1),public.fixture_payload(1))->>'ok')::boolean,'initial receipt');
SELECT public.fixture_assert((public.trace_submit_order_scan_candidate_v1(public.fixture_key(1),public.fixture_payload(1))->>'duplicate')::boolean,'same actor replay');
SELECT set_config('request.jwt.claim.sub','10000000-0000-4000-8000-000000000003',false);
SELECT public.fixture_expect_error('SELECT public.trace_submit_order_scan_candidate_v1(public.fixture_key(1),public.fixture_payload(1))','23505');
SELECT set_config('request.jwt.claim.sub','10000000-0000-4000-8000-000000000002',false);
SELECT public.fixture_assert((public.trace_submit_order_scan_candidate_v1(public.fixture_key(1,'dispatch_gate'),public.fixture_payload(1,'dispatch_gate'))->>'ok')::boolean,'independent gate actor order observation');
RESET ROLE;
SELECT public.fixture_assert((SELECT count(*)=2 FROM public.operational_scan_records),'exactly two distinct observations');
SELECT public.fixture_assert((SELECT count(*)=2 FROM public.ols_trace_mutation_receipts),'two receipts');
SELECT public.fixture_assert((SELECT count(*)=2 FROM public.ols_scan_history),'two history rows');
SELECT public.fixture_assert((SELECT count(*)=0 FROM public.operational_scan_records WHERE entity_type<>'order' OR scan_source='B2B_GATE_SCAN_V1'),'no B2B Gate proof');
-- Corrupt local display metadata and confirm replay repairs it from immutable receipt.
UPDATE public.ols_scan_history SET metadata=metadata||'{"central_sync_status":"failed","central_reference":"DRY-RUN-123","unrelated":"preserve"}'::jsonb WHERE metadata->>'central_idempotency_key'=public.fixture_key(1);
SET ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','10000000-0000-4000-8000-000000000001',false);
SELECT public.fixture_assert((public.trace_submit_order_scan_candidate_v1(public.fixture_key(1),public.fixture_payload(1))->>'duplicate')::boolean,'reconciliation replay');
RESET ROLE;
SELECT public.fixture_assert((SELECT h.metadata->>'central_reference'=r.response->>'central_reference' AND h.metadata->>'unrelated'='preserve' AND h.metadata->>'central_sync_status'='submitted' FROM public.ols_scan_history h JOIN public.ols_trace_mutation_receipts r ON r.idempotency_key=h.metadata->>'central_idempotency_key' WHERE r.idempotency_key=public.fixture_key(1)),'atomic history reconciliation');
-- Failure after the receipt insert must roll back the evidence and receipt too.
CREATE FUNCTION public.fixture_history_fail() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN
 IF NEW.scan_value='CTN-SO-2026-0003' THEN RAISE EXCEPTION 'SYNTHETIC_HISTORY_FAILURE' USING ERRCODE='P0001'; END IF; RETURN NEW;
END $$;
CREATE TRIGGER fixture_history_fail BEFORE INSERT ON public.ols_scan_history FOR EACH ROW EXECUTE FUNCTION public.fixture_history_fail();
SET ROLE authenticated;
SELECT public.fixture_expect_error('SELECT public.trace_submit_order_scan_candidate_v1(public.fixture_key(3),public.fixture_payload(3))','P0001');
RESET ROLE;
SELECT public.fixture_assert(NOT EXISTS(SELECT 1 FROM public.operational_scan_records WHERE idempotency_key=public.fixture_key(3)) AND NOT EXISTS(SELECT 1 FROM public.ols_trace_mutation_receipts WHERE idempotency_key=public.fixture_key(3)),'history failure rolls back all writes');
SELECT 'TRACE_ATOMIC_FIXTURE_SERIAL_PASS' AS marker;
