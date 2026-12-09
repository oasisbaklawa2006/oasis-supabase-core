-- 20261209140000_qa_buyer_payment_reservations
begin;
select plan(6);
select ok(not has_table_privilege('authenticated','public.qa_buyer_payment_sessions','SELECT'), 'session details private');
select ok(not has_function_privilege('authenticated','public.reserve_qa_buyer_payment_v1(uuid,uuid,text,text)','EXECUTE'), 'client cannot reserve directly');
select ok(not has_function_privilege('authenticated','public.reconcile_qa_buyer_payment_v1(uuid,bigint,text)','EXECUTE'), 'client cannot reconcile');
select ok(has_function_privilege('service_role','public.reserve_qa_buyer_payment_v1(uuid,uuid,text,text)','EXECUTE'), 'Edge can reserve');
select throws_ok($$select public.reserve_qa_buyer_payment_v1(null,null,'short','invalid')$$, '22023', 'PAYMENT_INPUT_INVALID', 'invalid input fails before lookup');
select throws_ok($$select public.reconcile_qa_buyer_payment_v1('00000000-0000-4000-8000-000000000001',1,'receipt')$$, '22023', 'PAYMENT_RECEIPT_MISMATCH', 'unknown receipt cannot mutate');
select * from finish();
rollback;
