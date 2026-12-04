-- Contract for migration 20261204003200_trace_central_order_scan_receipt_v1.sql.
-- Actual canonical schema, not the earlier synthetic role-helper shim.
-- All test fixtures roll back in the governed disposable pgTAP suite.
BEGIN;
SELECT plan(35);
SELECT has_function('public','trace_submit_order_scan_v1',array['text','jsonb','uuid','uuid'],'governed order receipt RPC');
SELECT ok(has_function_privilege('authenticated','public.trace_submit_order_scan_v1(text,jsonb,uuid,uuid)','EXECUTE'),'authenticated RPC grant');
SELECT ok(NOT has_function_privilege('anon','public.trace_submit_order_scan_v1(text,jsonb,uuid,uuid)','EXECUTE'),'anon denied');
SELECT ok(NOT has_function_privilege('service_role','public.trace_submit_order_scan_v1(text,jsonb,uuid,uuid)','EXECUTE'),'service_role cannot submit as staff');
SELECT ok(NOT has_function_privilege('authenticated','public._insert_trace_central_order_scan_v1(text,text,uuid,text,text,uuid,text,text)','EXECUTE'),'browser cannot call insert-only helper');
SELECT ok(NOT has_function_privilege('service_role','public._insert_trace_central_order_scan_v1(text,text,uuid,text,text,uuid,text,text)','EXECUTE'),'service_role cannot call insert-only helper');

INSERT INTO auth.users(id,email) VALUES
 ('a7100000-0000-4000-8000-000000000001','trace-order-dispatch-1@test.invalid'),
 ('a7100000-0000-4000-8000-000000000002','trace-order-gate-2@test.invalid'),
 ('a7100000-0000-4000-8000-000000000003','trace-order-dispatch-3@test.invalid'),
 ('a7100000-0000-4000-8000-000000000004','trace-order-sales-4@test.invalid'),
 ('a7100000-0000-4000-8000-000000000005','trace-order-inactive-5@test.invalid');
INSERT INTO public.users(id,role,is_active) VALUES
 ('a7100000-0000-4000-8000-000000000001','DISPATCH_MANAGER',true),
 ('a7100000-0000-4000-8000-000000000002','GATE_SECURITY',true),
 ('a7100000-0000-4000-8000-000000000003','DISPATCH_MANAGER',true),
 ('a7100000-0000-4000-8000-000000000004','SALES_EXECUTIVE',true),
 ('a7100000-0000-4000-8000-000000000005','DISPATCH_MANAGER',false);
INSERT INTO public.orders(id,order_number,tracking_token,order_origin,status) VALUES
 ('a7200000-0000-4000-8000-000000000001','SO-2099-999991','trace-order-test-1','SALES','cleared_for_dispatch'),
 ('a7200000-0000-4000-8000-000000000002','SO-2099-999992','trace-order-test-2','SALES','confirmed'),
 ('a7200000-0000-4000-8000-000000000003','SO-2099-999993','trace-order-test-3','SALES','cleared_for_dispatch');

CREATE FUNCTION pg_temp.trace_payload(n int,t text DEFAULT 'carton') RETURNS jsonb
LANGUAGE sql IMMUTABLE AS $$
 SELECT jsonb_build_object('contract_version','1.0','source_app','barcode_app','order_id','a7200000-0000-4000-8000-'||lpad(n::text,12,'0'),
 'order_number','SO-2099-99999'||n,'scan_type',t,'verification_type',CASE t WHEN 'carton' THEN 'identity_match' ELSE 'gate_check' END,
 'entity_type','order','barcode_value','CTN-SO-2099-99999'||n,'expected_barcode','CTN-SO-2099-99999'||n,
 'verification_status','verified','scan_source',CASE t WHEN 'carton' THEN 'barcode_app_carton_scan' ELSE 'barcode_app_gate_scan' END);
$$;
CREATE FUNCTION pg_temp.trace_key(n int,t text DEFAULT 'carton') RETURNS text
LANGUAGE sql IMMUTABLE AS $$
 SELECT 'barcode_app|'||t||'|CTN-SO-2099-99999'||n||'|a7200000-0000-4000-8000-'||lpad(n::text,12,'0')
$$;

-- Test-only helpers must be callable by the simulated authenticated role.
GRANT EXECUTE ON FUNCTION pg_temp.trace_payload(int,text), pg_temp.trace_key(int,text) TO authenticated;

-- Missing/unauthorized/inactive actors and malformed/spoofed contract.
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.role='authenticated';
SET LOCAL request.jwt.claim.sub='';
SELECT throws_like($$SELECT public.trace_submit_order_scan_v1(pg_temp.trace_key(1),pg_temp.trace_payload(1),NULL,auth.uid())$$,'%TRACE_SUBMIT_ACTOR_UNAUTHORIZED%','no authenticated actor');
SET LOCAL request.jwt.claim.sub='a7100000-0000-4000-8000-000000000004';
SELECT throws_like($$SELECT public.trace_submit_order_scan_v1(pg_temp.trace_key(1),pg_temp.trace_payload(1),NULL,auth.uid())$$,'%NOT_AUTHORIZED%','sales cannot record');
SET LOCAL request.jwt.claim.sub='a7100000-0000-4000-8000-000000000005';
SELECT throws_like($$SELECT public.trace_submit_order_scan_v1(pg_temp.trace_key(1),pg_temp.trace_payload(1),NULL,auth.uid())$$,'%TRACE_SUBMIT_ACTOR_UNAUTHORIZED%','inactive dispatch actor cannot record');
SET LOCAL request.jwt.claim.sub='a7100000-0000-4000-8000-000000000001';
SELECT throws_like($$SELECT public.trace_submit_order_scan_v1(pg_temp.trace_key(1,'dispatch_gate'),pg_temp.trace_payload(1,'dispatch_gate'),NULL,auth.uid())$$,'%independent security gate authority required%','dispatch cannot perform Gate observation');
SELECT throws_like($$SELECT public.trace_submit_order_scan_v1(pg_temp.trace_key(1),pg_temp.trace_payload(1),NULL,'a7100000-0000-4000-8000-000000000003')$$,'%TRACE_SUBMIT_ACTOR_MISMATCH%','stale queued account cannot submit as a switched session');
SELECT throws_like($$SELECT public.trace_submit_order_scan_v1('wrong-key',pg_temp.trace_payload(1),NULL,auth.uid())$$,'%TRACE_SUBMIT_BARCODE_OR_KEY_MISMATCH%','server derives canonical key');
SELECT throws_like($$SELECT public.trace_submit_order_scan_v1(pg_temp.trace_key(1),pg_temp.trace_payload(1)||'{"entity_type":"b2b_dispatch_carton"}',NULL,auth.uid())$$,'%TRACE_SUBMIT_INVALID_CONTRACT%','B2B identity spoof refused');
SELECT throws_like($$SELECT public.trace_submit_order_scan_v1(pg_temp.trace_key(1),pg_temp.trace_payload(1),'a7200000-0000-4000-8000-000000000099',auth.uid())$$,'%TRACE_SUBMIT_HISTORY_ID_MISMATCH%','foreign history reference refused');

-- Service-role and internal browser staff cannot forge the reserved namespace.
SELECT throws_like($$INSERT INTO public.operational_scan_records(scan_type,verification_type,entity_type,entity_id,order_id,barcode_value,verification_status,scan_source,correlation_id,metadata)
 VALUES('carton','identity_match','order','a7200000-0000-4000-8000-000000000001','a7200000-0000-4000-8000-000000000001','CTN-SO-2099-999991','verified','barcode_app_carton_scan','trace-direct-forgery','{"authority":"TRACE_CENTRAL_ORDER_SCAN_V1"}')$$,'%TRACE_ORDER_SCAN_DIRECT_INSERT_FORBIDDEN%','internal staff cannot forge authority');
RESET ROLE;
SET LOCAL ROLE service_role;
SELECT throws_like($$INSERT INTO public.operational_scan_records(scan_type,verification_type,entity_type,entity_id,order_id,barcode_value,verification_status,scan_source,correlation_id,idempotency_key)
 VALUES('carton','identity_match','order','a7200000-0000-4000-8000-000000000001','a7200000-0000-4000-8000-000000000001','CTN-SO-2099-999991','verified','barcode_app_carton_scan','trace-direct-forgery-2','trace_central_order_scan_v1|forged')$$,'%TRACE_ORDER_SCAN_DIRECT_INSERT_FORBIDDEN%','service role cannot forge namespace');
SELECT throws_like($$INSERT INTO public.ols_trace_mutation_receipts(idempotency_key,operation,payload_fingerprint,response,actor_id)
 VALUES('trace_central_order_scan_v1|forged','trace_central_order_scan_v1','forged','{}','a7100000-0000-4000-8000-000000000001')$$,'%TRACE_ORDER_RECEIPT_DIRECT_INSERT_FORBIDDEN%','service role cannot forge immutable receipt');
RESET ROLE;

SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub='a7100000-0000-4000-8000-000000000001';
SELECT is(public.trace_submit_order_scan_v1(pg_temp.trace_key(1),pg_temp.trace_payload(1),NULL,auth.uid())->>'receipt_authority','core_trace_order_scan_v1','valid authoritative receipt');
SELECT is(public.trace_submit_order_scan_v1(pg_temp.trace_key(1),pg_temp.trace_payload(1),NULL,auth.uid())->>'duplicate','true','same actor replay');
-- Simulate another device/session for the same actor with a different session timezone.
SET LOCAL request.jwt.claims='{"sub":"a7100000-0000-4000-8000-000000000001","role":"authenticated","session_id":"a7300000-0000-4000-8000-000000000002"}';
SET LOCAL TIME ZONE 'Asia/Kolkata';
SELECT is(public.trace_submit_order_scan_v1(pg_temp.trace_key(1),pg_temp.trace_payload(1),NULL,auth.uid())->>'duplicate','true','same actor replay survives different connection timezone and session claim');
SELECT is(current_setting('TimeZone'),'Asia/Kolkata','RPC restores caller timezone');
SET LOCAL TIME ZONE 'UTC';
SET LOCAL request.jwt.claim.sub='a7100000-0000-4000-8000-000000000003';
SELECT throws_like($$SELECT public.trace_submit_order_scan_v1(pg_temp.trace_key(1),pg_temp.trace_payload(1),NULL,auth.uid())$$,'%TRACE_SUBMIT_IDEMPOTENCY_CONFLICT%','different actor cannot obtain another receipt');
SET LOCAL request.jwt.claim.sub='a7100000-0000-4000-8000-000000000002';
SELECT throws_like($$SELECT public.trace_submit_order_scan_v1(pg_temp.trace_key(2,'dispatch_gate'),pg_temp.trace_payload(2,'dispatch_gate'),NULL,auth.uid())$$,'%TRACE_SUBMIT_ORDER_NOT_CLEARED%','Gate cannot observe uncleared order');
SELECT is(public.trace_submit_order_scan_v1(pg_temp.trace_key(1,'dispatch_gate'),pg_temp.trace_payload(1,'dispatch_gate'),NULL,auth.uid())->>'ok','true','cleared order observation by independent Gate actor');
RESET ROLE;
SELECT is((SELECT count(*)::int FROM public.operational_scan_records WHERE idempotency_key='trace_central_order_scan_v1|'||pg_temp.trace_key(1)),1,'one operational observation across replay');
SELECT is((SELECT count(*)::int FROM public.ols_trace_mutation_receipts WHERE idempotency_key='trace_central_order_scan_v1|'||pg_temp.trace_key(1)),1,'one immutable receipt across replay');
SELECT is((SELECT count(*)::int FROM public.ols_scan_history WHERE metadata->>'central_idempotency_key'=pg_temp.trace_key(1) AND metadata->>'central_receipt_authority'='core_trace_order_scan_v1'),1,'one authoritative history row');
SELECT is((SELECT count(*)::int FROM public.operational_scan_records WHERE order_id='a7200000-0000-4000-8000-000000000001' AND (entity_type='b2b_dispatch_carton' OR scan_source='B2B_GATE_SCAN_V1')),0,'order observations do not mint B2B Gate proof');
SELECT is((SELECT status FROM public.orders WHERE id='a7200000-0000-4000-8000-000000000001'),'cleared_for_dispatch','observation never transitions order status');
-- Reconciliation of a stale display row preserves unrelated history metadata.
UPDATE public.ols_scan_history SET metadata=metadata||'{"central_sync_status":"failed","central_reference":"legacy-wrong","central_payload":{"legacy":"wrong"},"note":"retain"}' WHERE metadata->>'central_idempotency_key'=pg_temp.trace_key(1);
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub='a7100000-0000-4000-8000-000000000001';
SELECT is(public.trace_submit_order_scan_v1(pg_temp.trace_key(1),pg_temp.trace_payload(1),NULL,auth.uid())->>'duplicate','true','reconciliation replay returns durable receipt');
RESET ROLE;
SELECT ok((SELECT h.metadata->>'central_reference'=r.response->>'central_reference' AND h.metadata->>'note'='retain' AND h.metadata->>'central_sync_status'='submitted' AND h.metadata->'central_payload'=pg_temp.trace_payload(1)
 FROM public.ols_scan_history h JOIN public.ols_trace_mutation_receipts r ON r.idempotency_key='trace_central_order_scan_v1|'||(h.metadata->>'central_idempotency_key')
 WHERE h.metadata->>'central_idempotency_key'=pg_temp.trace_key(1)),'history receipt and canonical payload reconciled without losing other metadata');

-- Inject a late history-write failure inside the isolated transaction. No evidence
-- from the preceding insert-only writer or receipt insertion may survive.
CREATE FUNCTION pg_temp.trace_reject_history_test() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.scan_value='CTN-SO-2099-999993' AND NEW.metadata->>'central_receipt_authority'='core_trace_order_scan_v1' THEN
    RAISE EXCEPTION 'TRACE_TEST_HISTORY_WRITE_FAILURE';
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER trace_test_abort_history BEFORE INSERT ON public.ols_scan_history
 FOR EACH ROW EXECUTE FUNCTION pg_temp.trace_reject_history_test();
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub='a7100000-0000-4000-8000-000000000001';
SELECT throws_like($$SELECT public.trace_submit_order_scan_v1(pg_temp.trace_key(3),pg_temp.trace_payload(3),NULL,auth.uid())$$,'%TRACE_TEST_HISTORY_WRITE_FAILURE%','injected late history failure aborts the complete RPC');
RESET ROLE;
SELECT is((SELECT count(*)::int FROM public.operational_scan_records WHERE idempotency_key='trace_central_order_scan_v1|'||pg_temp.trace_key(3)),0,'late failure rolls back scan insert');
SELECT is((SELECT count(*)::int FROM public.ols_trace_mutation_receipts WHERE idempotency_key='trace_central_order_scan_v1|'||pg_temp.trace_key(3)),0,'late failure rolls back receipt insert');
SELECT is((SELECT count(*)::int FROM public.ols_scan_history WHERE metadata->>'central_idempotency_key'=pg_temp.trace_key(3)),0,'late failure leaves no successful history');
DROP TRIGGER trace_test_abort_history ON public.ols_scan_history;

SELECT * FROM finish();
ROLLBACK;
