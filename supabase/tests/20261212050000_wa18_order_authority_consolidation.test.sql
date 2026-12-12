-- Contract test for 20261212050000_wa18_order_authority_consolidation.sql
-- WA-18 consolidated order/Gate authority contract. All data is rolled back.
BEGIN;
-- Also covers 20261212050100_wa18_claim_protocol_compatibility.sql.
SELECT plan(43);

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
 SELECT pg_temp.wa18_actor(n),'authenticated','authenticated','wa18-consolidated-'||n||'@test.invalid' FROM generate_series(1,7) n;
INSERT INTO public.users(id,role,is_active) VALUES
 (pg_temp.wa18_actor(1),'GATE_SECURITY',true),
 (pg_temp.wa18_actor(2),'DISPATCH_MANAGER',true),
 (pg_temp.wa18_actor(3),'GATE_SECURITY',false),
 (pg_temp.wa18_actor(4),'GATE_SECURITY',true),
 (pg_temp.wa18_actor(5),'SALES_EXECUTIVE',true),
 (pg_temp.wa18_actor(6),'SUPPORT_EXECUTIVE',true),
 (pg_temp.wa18_actor(7),'SALES_EXECUTIVE',true)
 ON CONFLICT (id) DO UPDATE SET role=EXCLUDED.role,is_active=EXCLUDED.is_active;
-- Exercise all three canonical membership sources, not the archived user_roles table.
INSERT INTO public.profiles(id,role) VALUES (pg_temp.wa18_actor(5),'DISPATCH_MANAGER')
 ON CONFLICT (id) DO UPDATE SET role=EXCLUDED.role;
INSERT INTO public.roles(role_key,role_name,is_active) VALUES ('wa18_unused_fixture','WA18 test inactive',false),
 ('dispatch_head','WA18 test dispatch',true),('dispatch_incharge','WA18 test inactive dispatch',false)
 ON CONFLICT (role_key) DO UPDATE SET is_active=EXCLUDED.is_active;
INSERT INTO public.user_role_map(user_id,role_id)
 SELECT pg_temp.wa18_actor(6),id FROM public.roles WHERE role_key='dispatch_head';
INSERT INTO public.user_role_map(user_id,role_id)
 SELECT pg_temp.wa18_actor(7),id FROM public.roles WHERE role_key='dispatch_incharge';
INSERT INTO auth.sessions(id,user_id,created_at,updated_at,not_after)
 SELECT pg_temp.wa18_session(n),pg_temp.wa18_actor(n),now(),now(),now()+interval '1 hour' FROM generate_series(1,7) n;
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

SELECT ok(to_regprocedure('public.trace_submit_order_scan_v1(text,jsonb,uuid,uuid)') IS NULL,'no parallel browser submission RPC');
SELECT ok(NOT has_function_privilege('anon','public.trace_scan_assert_actor_v1(uuid,text)','EXECUTE'),'anon cannot invoke trace_scan_assert_actor_v1(uuid,text)');
SELECT ok(NOT has_function_privilege('authenticated','public.trace_scan_assert_actor_v1(uuid,text)','EXECUTE'),'authenticated cannot invoke trace_scan_assert_actor_v1(uuid,text)');
SELECT ok(NOT has_function_privilege('anon','public.trace_scan_history_id_v1(text)','EXECUTE'),'anon cannot invoke trace_scan_history_id_v1(text)');
SELECT ok(NOT has_function_privilege('authenticated','public.trace_scan_history_id_v1(text)','EXECUTE'),'authenticated cannot invoke trace_scan_history_id_v1(text)');
SELECT ok(NOT has_function_privilege('anon','public.trace_scan_assert_history_v1(uuid,text,jsonb,uuid)','EXECUTE'),'anon cannot invoke trace_scan_assert_history_v1(uuid,text,jsonb,uuid)');
SELECT ok(NOT has_function_privilege('authenticated','public.trace_scan_assert_history_v1(uuid,text,jsonb,uuid)','EXECUTE'),'authenticated cannot invoke trace_scan_assert_history_v1(uuid,text,jsonb,uuid)');
SELECT ok(NOT has_function_privilege('anon','public.trace_scan_order_ingest_allowed_v1(jsonb)','EXECUTE'),'anon cannot invoke trace_scan_order_ingest_allowed_v1(jsonb)');
SELECT ok(NOT has_function_privilege('authenticated','public.trace_scan_order_ingest_allowed_v1(jsonb)','EXECUTE'),'authenticated cannot invoke trace_scan_order_ingest_allowed_v1(jsonb)');
SET LOCAL ROLE service_role;
SELECT ok(NOT has_function_privilege('authenticated','public.trace_scan_claim_v2(uuid,uuid,text,jsonb,uuid)','EXECUTE'),'v2 unavailable to authenticated');
SELECT ok(NOT has_function_privilege('anon','public.trace_scan_claim_v2(uuid,uuid,text,jsonb,uuid)','EXECUTE'),'v2 unavailable to anon');
SELECT throws_ok($q$SELECT public.trace_scan_claim_v1(pg_temp.wa18_actor(1),pg_temp.wa18_session(1),pg_temp.wa18_key(1),pg_temp.wa18_payload(1),public.trace_scan_history_id_v1(pg_temp.wa18_key(1)))$q$,'55000','SCAN_CLAIM_PROTOCOL_UPGRADE_REQUIRED','old Edge cannot claim eligible observation');
SELECT lives_ok($q$SELECT public.trace_scan_assert_actor_v1(pg_temp.wa18_actor(2),'carton')$q$,'primary users.role dispatch authority');
SELECT lives_ok($q$SELECT public.trace_scan_assert_actor_v1(pg_temp.wa18_actor(5),'carton')$q$,'profile dispatch authority');
SELECT lives_ok($q$SELECT public.trace_scan_assert_actor_v1(pg_temp.wa18_actor(6),'carton')$q$,'active mapped dispatch authority');
SELECT throws_ok($q$SELECT public.trace_scan_assert_actor_v1(pg_temp.wa18_actor(7),'carton')$q$,'42501','SCAN_TYPE_ROLE_REQUIRED','inactive mapped dispatch authority denied');
SELECT is(public.trace_scan_history_id_v1(pg_temp.wa18_key(1)),'747ecbf9-b242-4729-856d-877e8202b18d'::uuid,'independent SHA-256 deterministic history UUID vector');
SELECT throws_ok($q$SELECT pg_temp.wa18_claim(1,'dispatch_gate',2)$q$,'42501','SCAN_TYPE_ROLE_REQUIRED','dispatch membership cannot substitute Gate authority');
SELECT throws_ok($q$SELECT pg_temp.wa18_claim(1,'dispatch_gate',3)$q$,'42501','SCAN_ACTOR_UNAUTHORIZED','inactive security operator denied');
SELECT throws_ok($q$SELECT pg_temp.wa18_claim(2)$q$,'55000',NULL,'new uncleared Gate observation denied');
SELECT throws_ok($q$SELECT pg_temp.wa18_claim(3)$q$,'55000',NULL,'new cancelled Gate observation denied');
SELECT throws_ok($q$SELECT pg_temp.wa18_claim(4)$q$,'42501',NULL,'foreign deterministic history denied');
SELECT throws_ok($q$SELECT pg_temp.wa18_claim(5)$q$,'42501',NULL,'missing deterministic history denied');
SELECT throws_ok($q$SELECT public.trace_scan_claim_v2(pg_temp.wa18_actor(1),pg_temp.wa18_session(1),pg_temp.wa18_key(1),pg_temp.wa18_payload(1),NULL)$q$,'42501',NULL,'null history denied');
SELECT throws_ok($q$SELECT public.trace_scan_claim_v2(pg_temp.wa18_actor(1),pg_temp.wa18_session(1),pg_temp.wa18_key(1),pg_temp.wa18_payload(1),public.trace_scan_history_id_v1(pg_temp.wa18_key(2)))$q$,'42501',NULL,'nonmatching history UUID denied');
SELECT throws_ok($q$SELECT public.trace_scan_claim_v2(pg_temp.wa18_actor(1),pg_temp.wa18_session(1),pg_temp.wa18_key(1),pg_temp.wa18_payload(1)||'{"order_number":"SO-2099-999902"}'::jsonb,public.trace_scan_history_id_v1(pg_temp.wa18_key(1)))$q$,'22023',NULL,'authoritative order number mismatch denied');
SELECT throws_ok($q$SELECT public.trace_scan_claim_v2(pg_temp.wa18_actor(1),pg_temp.wa18_session(1),replace(pg_temp.wa18_key(1),'CTN-SO-2099-999901','CTN-SO-2099-999902'),pg_temp.wa18_payload(1)||'{"barcode_value":"CTN-SO-2099-999902","expected_barcode":"CTN-SO-2099-999902"}'::jsonb,NULL)$q$,'22023',NULL,'self-consistent but wrong authoritative barcode denied');
SELECT throws_ok($q$SELECT public.trace_scan_claim_v2(pg_temp.wa18_actor(1),pg_temp.wa18_session(1),replace(pg_temp.wa18_key(1),pg_temp.wa18_order(1)::text,pg_temp.wa18_order(9)::text),pg_temp.wa18_payload(1)||jsonb_build_object('order_id',pg_temp.wa18_order(9)),NULL)$q$,'22023',NULL,'unknown authoritative order denied');
SELECT throws_ok($q$SELECT public.trace_scan_claim_v2(pg_temp.wa18_actor(1),pg_temp.wa18_session(1),pg_temp.wa18_key(1),pg_temp.wa18_payload(1)||'{"actor_role":"ADMIN"}'::jsonb,NULL)$q$,'22023',NULL,'unexpected actor fields cannot enter provider payload');
SELECT is((SELECT count(*) FROM public.ols_central_scan_submissions WHERE idempotency_key LIKE 'barcode_app|%CTN-SO-2099-99990%'),0::bigint,'all denied claims leave ledger empty');
SELECT is(pg_temp.wa18_claim(1)->>'ingest_allowed','true','eligible Gate claim may ingest');
SELECT is(pg_temp.wa18_claim(1,'carton',2)->>'ingest_allowed','true','dispatch-capable membership may submit carton observation');
SELECT is(pg_temp.wa18_claim(1)->>'duplicate','true','exact same authorized claim is duplicate');
RESET ROLE;
UPDATE public.orders SET status='confirmed' WHERE id=pg_temp.wa18_order(1);
SET LOCAL ROLE service_role;
SELECT throws_ok($q$SELECT public.trace_scan_claim_v1(pg_temp.wa18_actor(1),pg_temp.wa18_session(1),pg_temp.wa18_key(1),pg_temp.wa18_payload(1),public.trace_scan_history_id_v1(pg_temp.wa18_key(1)))$q$,'55000','SCAN_CLAIM_PROTOCOL_UPGRADE_REQUIRED','old Edge cannot claim ineligible duplicate');
SELECT is(pg_temp.wa18_claim(1)->>'ingest_allowed','false','pending claim after clearance change may only read back');
SELECT is(pg_temp.wa18_claim(1)->>'duplicate','true','pending claim remains recoverable');
SELECT is(public.trace_scan_confirm_v1(pg_temp.wa18_actor(1),pg_temp.wa18_session(1),pg_temp.wa18_key(1),'CS-consolidated-proof',now())->>'readback_state','confirmed','previous committed signed receipt can reconcile after order progression');
SELECT is(public.trace_scan_readback_v1(pg_temp.wa18_actor(1),pg_temp.wa18_session(1),pg_temp.wa18_key(1))->>'status','submitted','existing receipt remains readable');
RESET ROLE;
UPDATE public.ols_scan_history SET metadata=metadata||'{"central_idempotency_key":"tampered"}'::jsonb WHERE id=public.trace_scan_history_id_v1(pg_temp.wa18_key(1));
SET LOCAL ROLE service_role;
SELECT throws_ok($q$SELECT public.trace_scan_readback_v1(pg_temp.wa18_actor(1),pg_temp.wa18_session(1),pg_temp.wa18_key(1))$q$,'42501',NULL,'tampered history cannot supply readback proof');
SELECT throws_ok($q$SELECT public.trace_scan_confirm_v1(pg_temp.wa18_actor(1),pg_temp.wa18_session(1),pg_temp.wa18_key(1),'CS-consolidated-proof',now())$q$,'42501',NULL,'tampered history cannot reconfirm');
RESET ROLE;
UPDATE public.users SET is_active=false WHERE id=pg_temp.wa18_actor(2);
SET LOCAL ROLE service_role;
SELECT throws_ok($q$SELECT public.trace_scan_readback_v1(pg_temp.wa18_actor(2),pg_temp.wa18_session(2),pg_temp.wa18_key(1,'carton'))$q$,'42501',NULL,'deactivated operator cannot read prior carton claim');
RESET ROLE;
SELECT is((SELECT count(*) FROM public.operational_scan_records WHERE order_id=pg_temp.wa18_order(1)),0::bigint,'Core ledger does not mint parallel operational or B2B Gate proof');
SELECT is((SELECT status FROM public.orders WHERE id=pg_temp.wa18_order(1)),'confirmed','observation does not transition order');
SELECT * FROM finish();
ROLLBACK;
