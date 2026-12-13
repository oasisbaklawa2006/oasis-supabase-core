-- FACT-D2C-01 Gate 1: isolated read-projection acceptance against canonical
-- retail schema. Test-only, no installed RPC, no settings activation, no stock,
-- P&A, B2B order, or gate mutation. All fixtures roll back.
BEGIN;
SELECT plan(17);

CREATE TEMP TABLE fact_fixture_ids(n int PRIMARY KEY, customer_id uuid, quote_id uuid, order_id uuid, intent_id uuid);
INSERT INTO fact_fixture_ids
SELECT n, gen_random_uuid(), gen_random_uuid(), gen_random_uuid(), gen_random_uuid()
FROM generate_series(1,11) n;
INSERT INTO public.retail_customers(id,phone_e164,phone_verified_at)
SELECT customer_id,'9190000010'||lpad(n::text,2,'0'),now() FROM fact_fixture_ids;
INSERT INTO public.retail_quotes(id,customer_id,idempotency_key,request_hash,response,total_inr,settings_snapshot,expires_at)
SELECT quote_id,customer_id,gen_random_uuid()::text,repeat('1',64),
 jsonb_build_object('quoteId',quote_id,'currency','INR','lines',jsonb_build_array(jsonb_build_object('productId','95100000-0000-0000-0000-00000000000a','quantity',2)),
 'totals',jsonb_build_object('inclusiveTotal',105.00),'shipTo',jsonb_build_object('pincode','110015','stateCode','07')),
 105.00,'{}'::jsonb,now()+interval '10 minutes' FROM fact_fixture_ids;
INSERT INTO public.retail_orders(id,customer_id,quote_id,idempotency_key,status,total_inr,snapshot,reservation_expires_at,paid_at,paid_after_reservation_expiry)
SELECT i.order_id,i.customer_id,i.quote_id,gen_random_uuid()::text,
 CASE WHEN n=2 THEN 'pending_payment' WHEN n=3 THEN 'cancelled' ELSE 'paid' END,
 q.total_inr,CASE WHEN n=8 THEN q.response||'{"lines":[]}'::jsonb ELSE q.response END,
 CASE WHEN n=5 THEN now()-interval '1 minute' ELSE now()+interval '10 minutes' END,
 CASE WHEN n=2 THEN NULL ELSE now() END,n=5
FROM fact_fixture_ids i JOIN public.retail_quotes q ON q.id=i.quote_id;
INSERT INTO public.retail_payment_intents(id,order_id,provider_code,amount_paise,settlement_account_ref,status,provider_order_id,provider_payment_id)
SELECT intent_id,order_id,'razorpay',10500,'TEST-NOT-A-REAL-ACCOUNT','captured',
 'order_facttest'||n,'pay_facttest'||n FROM fact_fixture_ids WHERE n IN (1,3,4,5,6,7,8,10,11);
INSERT INTO public.retail_payment_events(provider_event_id,event_type,intent_id,provider_order_id,provider_payment_id,amount_paise,currency,payload_hash,payload,processing_status)
SELECT 'evt_facttest'||n,CASE WHEN n=10 THEN 'order.paid' WHEN n=11 THEN 'payment.failed' ELSE 'payment.captured' END,intent_id,'order_facttest'||n,
 CASE WHEN n=7 THEN 'pay_other' ELSE 'pay_facttest'||n END,
 CASE WHEN n=4 THEN 10499 ELSE 10500 END,'INR',repeat('2',64),'{}',
 CASE WHEN n=6 THEN 'amount_mismatch' ELSE 'applied' END
FROM fact_fixture_ids WHERE n IN (1,3,4,5,6,7,8,10,11);

-- Candidate query is confined to a temporary function in the test transaction.
-- Payment evidence is necessary, never sufficient for acceptance.
CREATE FUNCTION pg_temp.fact_gate1(p_order uuid) RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
 SELECT jsonb_build_object('status','HOLD','reason',
 CASE
 WHEN o.status IS DISTINCT FROM 'paid' OR o.paid_at IS NULL THEN 'PAYMENT_NOT_CONFIRMED'
 WHEN o.paid_after_reservation_expiry OR o.reservation_expires_at<=now() THEN 'RESERVATION_REVALIDATION_REQUIRED'
 WHEN o.snapshot IS DISTINCT FROM q.response OR o.customer_id IS DISTINCT FROM q.customer_id
      OR o.total_inr IS DISTINCT FROM q.total_inr OR o.currency IS DISTINCT FROM q.currency
      OR jsonb_typeof(o.snapshot->'lines') IS DISTINCT FROM 'array' THEN 'SNAPSHOT_MISMATCH'
 WHEN jsonb_array_length(o.snapshot->'lines')=0 THEN 'SNAPSHOT_MISMATCH'
 WHEN NOT EXISTS (
   SELECT 1 FROM public.retail_payment_intents i JOIN public.retail_payment_events e ON e.intent_id=i.id
   WHERE i.order_id=o.id AND i.provider_code='razorpay' AND i.status='captured'
     AND i.currency=o.currency AND i.amount_paise=o.total_inr*100
     AND i.provider_order_id IS NOT NULL AND i.provider_payment_id IS NOT NULL
     AND e.provider_order_id=i.provider_order_id AND e.provider_payment_id=i.provider_payment_id
     AND e.amount_paise=i.amount_paise AND e.currency=i.currency
     AND e.event_type IN ('payment.captured','order.paid') AND e.processing_status='applied'
 ) THEN 'PAYMENT_EVIDENCE_MISSING_OR_MISMATCH'
 WHEN NOT o.stock_reservation_enforced THEN 'PHYSICAL_ALLOCATION_UNPROVEN'
 ELSE 'FACTORY_AUTHORITY_NOT_CERTIFIED'
 END,
 'stockAllocated',false,'dispatchAuthorized',false)
 FROM public.retail_orders o JOIN public.retail_quotes q ON q.id=o.quote_id WHERE o.id=p_order;
$$;

SELECT is((pg_temp.fact_gate1((SELECT order_id FROM fact_fixture_ids WHERE n=1))->>'reason'),'PHYSICAL_ALLOCATION_UNPROVEN','matched prepaid payment is not stock allocation');
SELECT is((pg_temp.fact_gate1((SELECT order_id FROM fact_fixture_ids WHERE n=2))->>'reason'),'PAYMENT_NOT_CONFIRMED','pending payment is held');
SELECT is((pg_temp.fact_gate1((SELECT order_id FROM fact_fixture_ids WHERE n=3))->>'reason'),'PAYMENT_NOT_CONFIRMED','cancelled order held despite captured payment');
SELECT is((pg_temp.fact_gate1((SELECT order_id FROM fact_fixture_ids WHERE n=4))->>'reason'),'PAYMENT_EVIDENCE_MISSING_OR_MISMATCH','wrong event amount held');
SELECT is((pg_temp.fact_gate1((SELECT order_id FROM fact_fixture_ids WHERE n=5))->>'reason'),'RESERVATION_REVALIDATION_REQUIRED','late capture held for revalidation');
SELECT is((pg_temp.fact_gate1((SELECT order_id FROM fact_fixture_ids WHERE n=6))->>'reason'),'PAYMENT_EVIDENCE_MISSING_OR_MISMATCH','non-applied provider event held');
SELECT is((pg_temp.fact_gate1((SELECT order_id FROM fact_fixture_ids WHERE n=7))->>'reason'),'PAYMENT_EVIDENCE_MISSING_OR_MISMATCH','provider payment association mismatch held');
SELECT is((pg_temp.fact_gate1((SELECT order_id FROM fact_fixture_ids WHERE n=8))->>'reason'),'SNAPSHOT_MISMATCH','altered order snapshot held');
SELECT is((pg_temp.fact_gate1((SELECT order_id FROM fact_fixture_ids WHERE n=9))->>'reason'),'PAYMENT_EVIDENCE_MISSING_OR_MISMATCH','paid status without any captured provider evidence remains held');
SELECT is((pg_temp.fact_gate1((SELECT order_id FROM fact_fixture_ids WHERE n=10))->>'reason'),'PHYSICAL_ALLOCATION_UNPROVEN','matched applied order.paid is payment evidence only');
SELECT is((pg_temp.fact_gate1((SELECT order_id FROM fact_fixture_ids WHERE n=11))->>'reason'),'PAYMENT_EVIDENCE_MISSING_OR_MISMATCH','payment.failed cannot establish successful payment evidence');
SELECT has_column('public','inventory_reservations','order_item_id','existing governed inventory line lineage must be preserved');
SELECT ok(pg_temp.fact_gate1(gen_random_uuid()) IS NULL,'unknown order does not create a factory receipt');
SELECT ok(NOT EXISTS(SELECT 1 FROM fact_fixture_ids WHERE pg_temp.fact_gate1(order_id)->>'status' IS DISTINCT FROM 'HOLD'),'every fixture remains HOLD; this is not runtime intake');
SELECT ok(NOT EXISTS(SELECT 1 FROM fact_fixture_ids WHERE pg_temp.fact_gate1(order_id)->>'stockAllocated' IS DISTINCT FROM 'false' OR pg_temp.fact_gate1(order_id)->>'dispatchAuthorized' IS DISTINCT FROM 'false'),'no synthetic stock or gate authority');
SELECT ok(NOT has_table_privilege('authenticated','public.retail_orders','UPDATE') AND NOT has_table_privilege('authenticated','public.retail_payment_events','INSERT'),'browser cannot manufacture paid state or provider evidence');
SELECT throws_ok(format('UPDATE public.retail_orders SET stock_reservation_enforced=true WHERE id=%L',(SELECT order_id FROM fact_fixture_ids WHERE n=1)),'23514',NULL,'canonical stock flag cannot be promoted by a paid order');
SELECT * FROM finish();
ROLLBACK;
