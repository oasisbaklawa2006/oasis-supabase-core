-- Contract test for 20261212090108_wa18_independent_provider_authority.sql
-- Real canonical schema and claim helpers; all fixtures and evidence roll back.
BEGIN;
SELECT no_plan();

CREATE FUNCTION pg_temp.wa18_order(n integer) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$
 SELECT ('a8200000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid
$$;
CREATE FUNCTION pg_temp.wa18_actor(n integer) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$
 SELECT ('a8100000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid
$$;
CREATE FUNCTION pg_temp.wa18_session(n integer) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$
 SELECT ('a8300000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid
$$;
CREATE FUNCTION pg_temp.wa18_payload(n integer,t text DEFAULT 'dispatch_gate') RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
 SELECT jsonb_build_object('contract_version','1.0','source_app','barcode_app','order_id',pg_temp.wa18_order(n),
 'order_number','SO-2099-99990'||n,'scan_type',t,
 'verification_type',CASE t WHEN 'carton' THEN 'identity_match' ELSE 'gate_check' END,
 'entity_type','order','barcode_value','CTN-SO-2099-99990'||n,'expected_barcode','CTN-SO-2099-99990'||n,
 'verification_status','verified','scan_source',CASE t WHEN 'carton' THEN 'barcode_app_carton_scan' ELSE 'barcode_app_gate_scan' END)
$$;
CREATE FUNCTION pg_temp.wa18_key(n integer,t text DEFAULT 'dispatch_gate') RETURNS text LANGUAGE sql IMMUTABLE AS $$
 SELECT 'barcode_app|'||t||'|CTN-SO-2099-99990'||n||'|'||pg_temp.wa18_order(n)::text
$$;
CREATE FUNCTION pg_temp.wa18_claim(n integer,t text DEFAULT 'dispatch_gate',actor integer DEFAULT 1) RETURNS jsonb LANGUAGE sql SECURITY INVOKER AS $$
 SELECT public.trace_scan_claim_v2(pg_temp.wa18_actor(actor),pg_temp.wa18_session(actor),
 pg_temp.wa18_key(n,t),pg_temp.wa18_payload(n,t),public.trace_scan_history_id_v1(pg_temp.wa18_key(n,t)))
$$;
GRANT EXECUTE ON FUNCTION pg_temp.wa18_order(integer),pg_temp.wa18_actor(integer),
 pg_temp.wa18_session(integer),pg_temp.wa18_payload(integer,text),pg_temp.wa18_key(integer,text),
 pg_temp.wa18_claim(integer,text,integer) TO service_role;

INSERT INTO auth.users(id,aud,role,email)
 SELECT pg_temp.wa18_actor(n),'authenticated','authenticated','wa18-consolidated-'||n||'@test.invalid' FROM generate_series(1,8) n;
INSERT INTO public.users(id,role,is_active) VALUES
 (pg_temp.wa18_actor(1),'GATE_SECURITY',true),
 (pg_temp.wa18_actor(2),'DISPATCH_MANAGER',true),
 (pg_temp.wa18_actor(3),'GATE_SECURITY',false),
 (pg_temp.wa18_actor(4),'GATE_SECURITY',true),
 (pg_temp.wa18_actor(5),'SALES_EXECUTIVE',true),
 (pg_temp.wa18_actor(6),'SUPPORT_EXECUTIVE',true),
 (pg_temp.wa18_actor(7),'SALES_EXECUTIVE',true),
 (pg_temp.wa18_actor(8),'SALES_EXECUTIVE',true)
 ON CONFLICT (id) DO UPDATE SET role=EXCLUDED.role,is_active=EXCLUDED.is_active;
-- Exercise all three canonical membership sources, not the archived user_roles table.
INSERT INTO public.profiles(id,role) VALUES (pg_temp.wa18_actor(5),'DISPATCH_MANAGER')
 ON CONFLICT (id) DO UPDATE SET role=EXCLUDED.role;
INSERT INTO public.roles(role_key,role_name,is_active) VALUES ('wa18_unused_fixture','WA18 test inactive',false),
 ('dispatch_head','WA18 test dispatch',true),('dispatch_incharge','WA18 test inactive dispatch',false),
 ('gate_security','WA18 test Gate',true)
 ON CONFLICT (role_key) DO UPDATE SET is_active=EXCLUDED.is_active;
INSERT INTO public.user_role_map(user_id,role_id)
 SELECT pg_temp.wa18_actor(6),id FROM public.roles WHERE role_key='dispatch_head';
INSERT INTO public.user_role_map(user_id,role_id)
 SELECT pg_temp.wa18_actor(7),id FROM public.roles WHERE role_key='dispatch_incharge';
INSERT INTO public.user_role_map(user_id,role_id)
 SELECT pg_temp.wa18_actor(8),id FROM public.roles WHERE role_key='gate_security';
INSERT INTO auth.sessions(id,user_id,created_at,updated_at,not_after)
 SELECT pg_temp.wa18_session(n),pg_temp.wa18_actor(n),now(),now(),now()+interval '1 hour' FROM generate_series(1,8) n;
INSERT INTO public.orders(id,order_number,tracking_token,order_origin,status) VALUES
 (pg_temp.wa18_order(1),'SO-2099-999901','wa18-consolidated-1','SALES','cleared_for_dispatch'),
 (pg_temp.wa18_order(2),'SO-2099-999902','wa18-consolidated-2','SALES','confirmed'),
 (pg_temp.wa18_order(3),'SO-2099-999903','wa18-consolidated-3','SALES','cancelled'),
 (pg_temp.wa18_order(4),'SO-2099-999904','wa18-consolidated-4','SALES','cleared_for_dispatch'),
 (pg_temp.wa18_order(5),'SO-2099-999905','wa18-consolidated-5','SALES','cleared_for_dispatch');
INSERT INTO public.ols_scan_history(id,scan_value,scan_context,user_id,result,metadata)
 SELECT public.trace_scan_history_id_v1(pg_temp.wa18_key(n)),pg_temp.wa18_payload(n)->>'barcode_value',
 'gate_ctn_so',pg_temp.wa18_actor(1),'green',jsonb_build_object('central_idempotency_key',pg_temp.wa18_key(n),'central_payload',pg_temp.wa18_payload(n))
 FROM generate_series(1,3) n;
INSERT INTO public.ols_scan_history(id,scan_value,scan_context,user_id,result,metadata) VALUES
 (public.trace_scan_history_id_v1(pg_temp.wa18_key(4)),pg_temp.wa18_payload(4)->>'barcode_value','gate_ctn_so',pg_temp.wa18_actor(4),'green',jsonb_build_object('central_idempotency_key',pg_temp.wa18_key(4),'central_payload',pg_temp.wa18_payload(4))),
 (public.trace_scan_history_id_v1(pg_temp.wa18_key(1,'carton')),pg_temp.wa18_payload(1,'carton')->>'barcode_value','carton_identity',pg_temp.wa18_actor(2),'green',jsonb_build_object('central_idempotency_key',pg_temp.wa18_key(1,'carton'),'central_payload',pg_temp.wa18_payload(1,'carton')));


CREATE FUNCTION pg_temp.wa18_raw(n integer,t text DEFAULT 'dispatch_gate') RETURNS text LANGUAGE sql IMMUTABLE AS $$
 SELECT jsonb_build_object('idempotency_key',pg_temp.wa18_key(n,t),'payload',pg_temp.wa18_payload(n,t))::text
$$;
CREATE FUNCTION pg_temp.wa18_digest(raw text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
 SELECT encode(extensions.digest(convert_to(raw,'UTF8'),'sha256'),'hex')
$$;
CREATE FUNCTION pg_temp.wa18_provider_commit(n integer,t text DEFAULT 'dispatch_gate') RETURNS jsonb LANGUAGE sql SECURITY INVOKER AS $$
 SELECT public.wa18_provider_commit_v1(pg_temp.wa18_key(n,t),pg_temp.wa18_payload(n,t),pg_temp.wa18_digest(pg_temp.wa18_raw(n,t)),pg_temp.wa18_raw(n,t))
$$;
GRANT EXECUTE ON FUNCTION pg_temp.wa18_raw(integer,text),pg_temp.wa18_digest(text),pg_temp.wa18_provider_commit(integer,text) TO service_role;

SELECT ok(EXISTS(SELECT 1 FROM pg_roles WHERE rolname='ob_wa18_provider_writer_v1' AND NOT rolcanlogin AND NOT rolinherit AND NOT rolbypassrls AND NOT rolsuper),'dedicated writer is restricted NOLOGIN');
SELECT ok(has_table_privilege('ob_wa18_provider_writer_v1','public.operational_scan_records','INSERT'),'writer insert allowed');
SELECT ok(NOT has_table_privilege('ob_wa18_provider_writer_v1','public.operational_scan_records','SELECT'),'writer cannot read');
SELECT ok(NOT has_table_privilege('ob_wa18_provider_writer_v1','public.operational_scan_records','UPDATE'),'writer cannot update');
SELECT ok(NOT has_table_privilege('ob_wa18_provider_writer_v1','public.operational_scan_records','DELETE'),'writer cannot delete');
SELECT ok(NOT has_schema_privilege('ob_wa18_provider_writer_v1','public','CREATE'),'writer cannot create schema objects');
SELECT ok(NOT pg_has_role('service_role','ob_wa18_provider_writer_v1','MEMBER'),'service role cannot impersonate writer');
SELECT ok(NOT pg_has_role('authenticated','ob_wa18_provider_writer_v1','MEMBER'),'authenticated cannot impersonate writer');
SELECT ok(NOT pg_has_role('anon','ob_wa18_provider_writer_v1','MEMBER'),'anon cannot impersonate writer');
SELECT ok((SELECT relrowsecurity FROM pg_class WHERE oid='public.wa18_provider_receipt_links'::regclass),'receipt links RLS enabled');
SELECT ok((SELECT relrowsecurity FROM pg_class WHERE oid='public.operational_scan_records'::regclass),'operational evidence RLS enabled');
SELECT ok(EXISTS(SELECT 1 FROM pg_policies WHERE schemaname='public' AND tablename='operational_scan_records' AND policyname='wa18_provider_writer_v1_insert' AND cmd='INSERT'),'dedicated insert policy present');
SELECT ok(NOT has_table_privilege('service_role','public.wa18_provider_receipt_links','INSERT'),'service cannot manufacture receipt link');
SELECT ok(NOT has_table_privilege('service_role','public.wa18_provider_receipt_links','SELECT'),'service cannot directly read links');
SELECT ok(NOT has_table_privilege('authenticated','public.wa18_provider_receipt_links','SELECT'),'authenticated cannot read links');
SELECT ok(NOT has_table_privilege('anon','public.wa18_provider_receipt_links','SELECT'),'anon cannot read links');
SELECT ok(NOT has_function_privilege('service_role','public.wa18_provider_insert_v1(uuid,text,text,jsonb,uuid,uuid)','EXECUTE'),'service cannot invoke private writer');
SELECT ok(NOT has_function_privilege('authenticated','public.wa18_provider_insert_v1(uuid,text,text,jsonb,uuid,uuid)','EXECUTE'),'authenticated cannot invoke private writer');
SELECT ok(NOT has_function_privilege('anon','public.wa18_provider_insert_v1(uuid,text,text,jsonb,uuid,uuid)','EXECUTE'),'anon cannot invoke private writer');
SELECT ok(NOT has_function_privilege('authenticated','public.wa18_provider_commit_v1(text,jsonb,text,text)','EXECUTE'),'authenticated cannot commit');
SELECT ok(NOT has_function_privilege('anon','public.wa18_provider_commit_v1(text,jsonb,text,text)','EXECUTE'),'anon cannot commit');
SELECT ok(NOT has_function_privilege('authenticated','public.wa18_provider_readback_v1(text)','EXECUTE'),'authenticated cannot read back');
SELECT ok(NOT has_function_privilege('anon','public.wa18_provider_readback_v1(text)','EXECUTE'),'anon cannot read back');
SELECT ok(has_function_privilege('service_role','public.wa18_provider_commit_v1(text,jsonb,text,text)','EXECUTE'),'service has governed commit');
SELECT ok(has_function_privilege('service_role','public.wa18_provider_readback_v1(text)','EXECUTE'),'service has governed readback');

-- Establish the real v2 claims, not a synthetic pending row.
SET LOCAL ROLE service_role;
SELECT is(public.wa18_provider_readback_v1(pg_temp.wa18_key(1))->>'kind','missing','claimless readback absent');
SELECT throws_ok($q$SELECT pg_temp.wa18_provider_commit(1)$q$,'42501','WA18_PROVIDER_CLAIM_REQUIRED','claimless commit denied');
SELECT is(pg_temp.wa18_claim(1)->>'ingest_allowed','true','real Gate claim eligible');
SELECT is(pg_temp.wa18_claim(1,'carton',2)->>'ingest_allowed','true','real carton claim eligible');
SELECT is(pg_temp.wa18_claim(4,'dispatch_gate',4)->>'ingest_allowed','true','second Gate claim eligible');
SELECT is(public.wa18_provider_readback_v1(pg_temp.wa18_key(1))->>'kind','missing','pending claim is not provider evidence');
SELECT throws_ok($q$SELECT public.wa18_provider_commit_v1(pg_temp.wa18_key(1),pg_temp.wa18_payload(1),repeat('0',64),pg_temp.wa18_raw(1))$q$,'22023','WA18_PROVIDER_INVALID_ENVELOPE','wrong wire digest denied');
SELECT is(pg_temp.wa18_provider_commit(1)->>'kind','committed','canonical Gate evidence committed');
SELECT is(pg_temp.wa18_provider_commit(1),public.wa18_provider_readback_v1(pg_temp.wa18_key(1)),'duplicate commit equals independent receipt');
SELECT is(pg_temp.wa18_provider_commit(1)->'receipt'->>'ingest_sha256',pg_temp.wa18_digest(pg_temp.wa18_raw(1)),'original byte digest persists');
SELECT throws_ok($q$SELECT public.wa18_provider_commit_v1(pg_temp.wa18_key(1),pg_temp.wa18_payload(1),pg_temp.wa18_digest(pg_temp.wa18_raw(1)||' '),pg_temp.wa18_raw(1)||' ')$q$,'23505','WA18_PROVIDER_DIGEST_CONFLICT','different wire bytes conflict');
SELECT is(pg_temp.wa18_provider_commit(1,'carton')->>'kind','committed','canonical dispatch member carton evidence committed');
RESET ROLE;

SELECT is((SELECT count(*) FROM public.wa18_provider_receipt_links WHERE idempotency_key=pg_temp.wa18_key(1)),1::bigint,'one immutable Gate receipt linkage');
SELECT is((SELECT count(*) FROM public.operational_scan_records WHERE idempotency_key=pg_temp.wa18_key(1)),1::bigint,'one real Gate evidence row');
SELECT ok(EXISTS(SELECT 1 FROM public.wa18_provider_receipt_links l JOIN public.operational_scan_records e ON e.id=l.evidence_id WHERE l.idempotency_key=pg_temp.wa18_key(1) AND e.actor_id=pg_temp.wa18_actor(1) AND e.order_id=pg_temp.wa18_order(1) AND e.entity_type='order' AND e.scan_source='WA18_CENTRAL_PROVIDER_V1' AND e.metadata->>'scan_history_id'=public.trace_scan_history_id_v1(l.idempotency_key)::text),'receipt is linked to actual actor/order/history evidence');
SELECT is((SELECT status FROM public.orders WHERE id=pg_temp.wa18_order(1)),'cleared_for_dispatch','no order transition');
SELECT is((SELECT status FROM public.ols_central_scan_submissions WHERE idempotency_key=pg_temp.wa18_key(1)),'ready_to_submit','provider does not confirm Core transport ledger');
SELECT throws_ok($q$UPDATE public.wa18_provider_receipt_links SET ingest_sha256=repeat('a',64) WHERE idempotency_key=pg_temp.wa18_key(1)$q$,'42501','WA18_PROVIDER_LINK_IMMUTABLE','receipt link immutable even to owner');
SELECT throws_ok($q$DELETE FROM public.wa18_provider_receipt_links WHERE idempotency_key=pg_temp.wa18_key(1)$q$,'42501','WA18_PROVIDER_LINK_IMMUTABLE','receipt cannot be deleted');
SELECT throws_ok($q$INSERT INTO public.operational_scan_records(id,scan_type,verification_type,entity_type,entity_id,order_id,barcode_value,expected_barcode,verification_status,scan_source,actor_id,actor_role,correlation_id,idempotency_key,metadata) VALUES(gen_random_uuid(),'dispatch_gate','gate_check','order',pg_temp.wa18_order(1),pg_temp.wa18_order(1),'CTN-SO-2099-999901','CTN-SO-2099-999901','verified','barcode_app_gate_scan',pg_temp.wa18_actor(1),'GATE_SECURITY','wa18-legacy-alias',upper(pg_temp.wa18_key(1)),'{}')$q$,'23505','WA18_PROVIDER_KEY_ALREADY_COMMITTED','legacy case alias cannot duplicate provider evidence');
-- Canonical evidence is append-only; prove direct provenance forgery is rejected.
SELECT throws_ok($q$INSERT INTO public.operational_scan_records(id,scan_type,verification_type,entity_type,entity_id,order_id,barcode_value,expected_barcode,verification_status,scan_source,actor_id,actor_role,correlation_id,idempotency_key,metadata) VALUES(gen_random_uuid(),'dispatch_gate','gate_check','order',pg_temp.wa18_order(4),pg_temp.wa18_order(4),'CTN-SO-2099-999904','CTN-SO-2099-999904','verified','WA18_CENTRAL_PROVIDER_V1',pg_temp.wa18_actor(4),'GATE_SECURITY','wa18-forged',pg_temp.wa18_key(4),'{"authority":"WA18_CENTRAL_PROVIDER_V1"}')$q$,'42501','WA18_PROVIDER_EVIDENCE_WRITE_DENIED','owner cannot forge dedicated writer provenance');
UPDATE public.orders SET status='confirmed' WHERE id=pg_temp.wa18_order(4);
SET LOCAL ROLE service_role;
SELECT throws_ok($q$SELECT pg_temp.wa18_provider_commit(4)$q$,'55000','WA18_PROVIDER_ORDER_NOT_ELIGIBLE','eligibility rechecked after claim');
RESET ROLE;
UPDATE public.orders SET status='cleared_for_dispatch' WHERE id=pg_temp.wa18_order(4);
UPDATE auth.sessions SET not_after=clock_timestamp()-interval '1 minute' WHERE id=pg_temp.wa18_session(4);
SET LOCAL ROLE service_role;
SELECT throws_ok($q$SELECT pg_temp.wa18_provider_commit(4)$q$,'42501','WA18_PROVIDER_ACTOR_SESSION_DENIED','expired session denied at provider');
RESET ROLE;
UPDATE auth.sessions SET not_after=clock_timestamp()+interval '1 hour' WHERE id=pg_temp.wa18_session(4);
UPDATE public.ols_scan_history SET result='red' WHERE id=public.trace_scan_history_id_v1(pg_temp.wa18_key(4));
SET LOCAL ROLE service_role;
SELECT throws_ok($q$SELECT pg_temp.wa18_provider_commit(4)$q$,'42501','WA18_PROVIDER_HISTORY_DENIED','changed deterministic history denied');
RESET ROLE;
SELECT is((SELECT count(*) FROM public.wa18_provider_receipt_links WHERE idempotency_key=pg_temp.wa18_key(4)),0::bigint,'denied attempts leave no evidence linkage');

-- Provider parity across all canonical membership sources; each denied commit
-- has a distinct key and must leave no evidence or receipt.
INSERT INTO public.orders(id,order_number,tracking_token,order_origin,status)
 SELECT pg_temp.wa18_order(n),'SO-2099-99990'||n,'wa18-provider-membership-'||n,'SALES','cleared_for_dispatch'
 FROM generate_series(6,8) n;
INSERT INTO public.ols_scan_history(id,scan_value,scan_context,user_id,result,metadata)
 SELECT public.trace_scan_history_id_v1(pg_temp.wa18_key(n,t)),pg_temp.wa18_payload(n,t)->>'barcode_value',
 CASE WHEN t='carton' THEN 'carton_identity' ELSE 'gate_ctn_so' END,
 pg_temp.wa18_actor(a),'green',jsonb_build_object('central_idempotency_key',pg_temp.wa18_key(n,t),'central_payload',pg_temp.wa18_payload(n,t))
 FROM (VALUES (2,'carton',5),(4,'carton',6),(5,'carton',7),(7,'carton',6),(6,'dispatch_gate',1),(8,'dispatch_gate',8)) s(n,t,a);
SELECT ok(EXISTS(SELECT 1 FROM pg_index WHERE indexrelid='public.wa18_provider_operational_key_casefold_v1'::regclass AND NOT indisunique AND indisvalid),'normalized evidence lookup index preserves aliases');
SELECT ok(EXISTS(SELECT 1 FROM pg_index WHERE indexrelid='public.ols_central_scan_submissions_casefold_idx'::regclass AND NOT indisunique AND indisvalid),'normalized claim lookup index preserves aliases');
SET LOCAL ROLE service_role;
SELECT is(pg_temp.wa18_claim(2,'carton',5)->>'ingest_allowed','true','profile-only Dispatch claim eligible');
SELECT is(pg_temp.wa18_provider_commit(2,'carton')->>'kind','committed','profile-only Dispatch provider allowed');
SELECT is(pg_temp.wa18_claim(4,'carton',6)->>'ingest_allowed','true','mapped Dispatch claim eligible');
SELECT is(pg_temp.wa18_provider_commit(4,'carton')->>'kind','committed','active mapped Dispatch provider allowed');
SELECT throws_ok($q$SELECT pg_temp.wa18_claim(5,'carton',7)$q$,'42501','SCAN_TYPE_ROLE_REQUIRED','inactive mapped membership cannot claim');
SELECT is(pg_temp.wa18_claim(7,'carton',6)->>'ingest_allowed','true','mapped claim before revocation');
SELECT is(pg_temp.wa18_claim(6,'dispatch_gate',1)->>'ingest_allowed','true','Gate claim before reassignment');
SELECT is(pg_temp.wa18_claim(8,'dispatch_gate',8)->>'ingest_allowed','true','mapped Gate claim before role deactivation');
RESET ROLE;
UPDATE public.roles SET is_active=true WHERE role_key='dispatch_incharge';
SET LOCAL ROLE service_role;
SELECT is(pg_temp.wa18_claim(5,'carton',7)->>'ingest_allowed','true','mapped claim before role deactivation');
RESET ROLE;
UPDATE public.roles SET is_active=false WHERE role_key='dispatch_incharge';
UPDATE public.roles SET is_active=false WHERE role_key='gate_security';
DELETE FROM public.user_role_map WHERE user_id=pg_temp.wa18_actor(6);
UPDATE public.users SET role='DISPATCH_MANAGER' WHERE id=pg_temp.wa18_actor(1);
SET LOCAL ROLE service_role;
SELECT throws_ok($q$SELECT pg_temp.wa18_provider_commit(5,'carton')$q$,'42501','WA18_PROVIDER_ROLE_DENIED','deactivated mapped role denied at commit');
SELECT throws_ok($q$SELECT pg_temp.wa18_provider_commit(7,'carton')$q$,'42501','WA18_PROVIDER_ROLE_DENIED','revoked mapped membership denied at commit');
SELECT throws_ok($q$SELECT pg_temp.wa18_provider_commit(6,'dispatch_gate')$q$,'42501','WA18_PROVIDER_ROLE_DENIED','Dispatch reassignment cannot commit prior Gate claim');
SELECT throws_ok($q$SELECT pg_temp.wa18_provider_commit(8,'dispatch_gate')$q$,'42501','WA18_PROVIDER_ROLE_DENIED','deactivated mapped Gate role denied at commit');
RESET ROLE;
SELECT is((SELECT count(*) FROM public.wa18_provider_receipt_links WHERE idempotency_key IN (pg_temp.wa18_key(5,'carton'),pg_temp.wa18_key(7,'carton'),pg_temp.wa18_key(6),pg_temp.wa18_key(8))),0::bigint,'role denials leave no receipt links');
SELECT is((SELECT count(*) FROM public.operational_scan_records WHERE idempotency_key IN (pg_temp.wa18_key(5,'carton'),pg_temp.wa18_key(7,'carton'),pg_temp.wa18_key(6),pg_temp.wa18_key(8))),0::bigint,'role denials leave no operational evidence');

SELECT * FROM finish();
ROLLBACK;
