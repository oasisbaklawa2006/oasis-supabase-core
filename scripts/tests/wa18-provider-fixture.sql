\set ON_ERROR_STOP on
-- Minimal disposable PostgreSQL shape fixture, not the canonical Supabase schema.
-- Only run against the isolated hosted postgres service named wa18_provider_fixture.
DO $$ BEGIN
  IF current_database() <> 'wa18_provider_fixture' OR current_user <> 'postgres' THEN
    RAISE EXCEPTION 'fixture database identity mismatch';
  END IF;
END $$;
CREATE ROLE anon NOLOGIN;
CREATE ROLE authenticated NOLOGIN;
CREATE ROLE service_role NOLOGIN;
CREATE SCHEMA auth;
CREATE SCHEMA extensions;
CREATE EXTENSION pgcrypto SCHEMA extensions;
CREATE TABLE public.users(id uuid PRIMARY KEY, role text NOT NULL, is_active boolean NOT NULL);
CREATE TABLE public.profiles(id uuid PRIMARY KEY, role text);
CREATE TABLE public.roles(id uuid PRIMARY KEY, role_key text, is_active boolean);
CREATE TABLE public.user_role_map(user_id uuid, role_id uuid REFERENCES public.roles(id), PRIMARY KEY(user_id,role_id));
CREATE TABLE auth.sessions(id uuid PRIMARY KEY,user_id uuid NOT NULL,not_after timestamptz);
CREATE TABLE public.orders(id uuid PRIMARY KEY,order_number text NOT NULL,status text NOT NULL);
CREATE TABLE public.ols_scan_history(id uuid PRIMARY KEY,scan_value text,scan_context text,user_id uuid,result text,metadata jsonb);
CREATE TABLE public.ols_central_scan_submissions(
  idempotency_key text PRIMARY KEY,payload jsonb,scan_history_id uuid,created_by uuid,
  operator_session_id uuid,status text,readback_state text);
CREATE TABLE public.operational_scan_records(
  id uuid PRIMARY KEY,scan_type text,verification_type text,entity_type text,entity_id uuid,order_id uuid REFERENCES public.orders(id),
  barcode_value text,expected_barcode text,verification_status text,scan_source text,actor_id uuid,actor_role text,
  correlation_id text,idempotency_key text UNIQUE,metadata jsonb,created_at timestamptz NOT NULL DEFAULT clock_timestamp());
ALTER TABLE public.operational_scan_records ENABLE ROW LEVEL SECURITY;
CREATE POLICY fixture_service_scan_access ON public.operational_scan_records FOR ALL TO service_role USING (true) WITH CHECK (true);
GRANT SELECT,INSERT,UPDATE,DELETE ON public.operational_scan_records TO service_role;
-- Mirrors only the tested helper interfaces; canonical definitions must be separately replayed.
CREATE FUNCTION public.is_internal_staff(p_actor uuid) RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT EXISTS(SELECT 1 FROM public.users WHERE id=p_actor AND is_active)
$$;
CREATE FUNCTION public.get_user_role(p_actor uuid) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT role FROM public.users WHERE id=p_actor
$$;
CREATE FUNCTION public.trace_scan_session_active_v1(p_operator_id uuid,p_session_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
  SELECT current_setting('role',true)='service_role' AND EXISTS (
    SELECT 1 FROM auth.sessions s WHERE s.id=p_session_id AND s.user_id=p_operator_id
      AND (s.not_after IS NULL OR s.not_after>now()))
$$;
CREATE FUNCTION public.trace_scan_history_id_v1(p_key text)
RETURNS uuid LANGUAGE sql IMMUTABLE STRICT AS $$
  SELECT encode(set_byte(set_byte(bytes,6,(get_byte(bytes,6)&15)|64),8,(get_byte(bytes,8)&63)|128),'hex')::uuid
  FROM (SELECT substring(extensions.digest(convert_to('ols_scan_history:'||p_key,'UTF8'),'sha256') FROM 1 FOR 16) AS bytes) b
$$;
CREATE SCHEMA fixture;
GRANT USAGE ON SCHEMA fixture TO service_role;
CREATE FUNCTION fixture.order_id(n integer) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$
 SELECT ('a8200000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid
$$;
CREATE FUNCTION fixture.key(n integer) RETURNS text LANGUAGE sql IMMUTABLE AS $$
 SELECT 'barcode_app|dispatch_gate|CTN-SO-2099-99990'||n||'|'||fixture.order_id(n)::text
$$;
CREATE FUNCTION fixture.payload(n integer) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
 SELECT jsonb_build_object('contract_version','1.0','source_app','barcode_app','order_id',fixture.order_id(n),
 'order_number','SO-2099-99990'||n,'scan_type','dispatch_gate','verification_type','gate_check',
 'entity_type','order','barcode_value','CTN-SO-2099-99990'||n,'expected_barcode','CTN-SO-2099-99990'||n,
 'verification_status','verified','scan_source','barcode_app_gate_scan')
$$;
CREATE FUNCTION fixture.raw(n integer) RETURNS text LANGUAGE sql IMMUTABLE AS $$
 SELECT CASE WHEN n=1 THEN '{"idempotency_key":"barcode_app|dispatch_gate|CTN-SO-2099-999901|a8200000-0000-4000-8000-000000000001","payload":{"barcode_value":"CTN-SO-2099-999901","contract_version":"1.0","entity_type":"order","expected_barcode":"CTN-SO-2099-999901","order_id":"a8200000-0000-4000-8000-000000000001","order_number":"SO-2099-999901","scan_source":"barcode_app_gate_scan","scan_type":"dispatch_gate","source_app":"barcode_app","verification_status":"verified","verification_type":"gate_check"}}' ELSE jsonb_build_object('idempotency_key',fixture.key(n),'payload',fixture.payload(n))::text END
$$;
CREATE FUNCTION fixture.digest(p_raw text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
 SELECT encode(extensions.digest(convert_to(p_raw,'UTF8'),'sha256'),'hex')
$$;
GRANT USAGE ON SCHEMA extensions TO service_role;
INSERT INTO public.users VALUES ('a8100000-0000-4000-8000-000000000001','GATE_SECURITY',true);
INSERT INTO auth.sessions VALUES ('a8300000-0000-4000-8000-000000000001','a8100000-0000-4000-8000-000000000001',now()+interval '1 hour');
INSERT INTO public.orders SELECT fixture.order_id(n),'SO-2099-99990'||n,'cleared_for_dispatch' FROM generate_series(1,9) n;
INSERT INTO public.ols_scan_history SELECT public.trace_scan_history_id_v1(fixture.key(n)),fixture.payload(n)->>'barcode_value',
 'gate_ctn_so','a8100000-0000-4000-8000-000000000001','green',
 jsonb_build_object('central_idempotency_key',fixture.key(n),'central_payload',fixture.payload(n)) FROM generate_series(1,9) n;
INSERT INTO public.ols_central_scan_submissions SELECT fixture.key(n),fixture.payload(n),
 public.trace_scan_history_id_v1(fixture.key(n)),'a8100000-0000-4000-8000-000000000001',
 'a8300000-0000-4000-8000-000000000001','ready_to_submit','unverified' FROM generate_series(1,8) n;
