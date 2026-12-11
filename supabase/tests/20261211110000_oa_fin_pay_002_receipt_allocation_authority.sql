-- Contract for migration 20261211110000_oa_fin_pay_002_receipt_allocation_authority.sql.
-- Receipt allocation and zero-auto-refund wallet variance posting. Disposable, rolled-back fixtures only.
BEGIN;
SELECT plan(43);

SELECT has_table('public','finance_receipts','original bank receipts recognised once');
SELECT has_table('public','finance_receipt_allocations','receipt to invoice allocation lines');
SELECT has_table('public','final_invoice_variance_credits','one variance credit per final invoice');
SELECT ok(NOT has_table_privilege('authenticated','public.finance_receipts','INSERT'),'no direct receipt writes');
SELECT ok(NOT has_table_privilege('service_role','public.finance_receipts','INSERT'),'no service-role receipt shortcut');
SELECT ok(NOT has_table_privilege('authenticated','public.finance_receipt_allocations','INSERT'),'no direct allocation writes');
SELECT ok(NOT has_table_privilege('authenticated','public.final_invoice_variance_credits','INSERT'),'no direct variance writes');

SELECT ok(NOT has_function_privilege('authenticated','public.post_finance_receipt_v1(uuid,text,bigint,date,text,text,uuid[],text)','EXECUTE'),'receipt posting held pending activation review');
SELECT ok(NOT has_function_privilege('service_role','public.post_finance_receipt_v1(uuid,text,bigint,date,text,text,uuid[],text)','EXECUTE'),'no service-role receipt posting');
SELECT ok(NOT has_function_privilege('anon','public.post_finance_receipt_v1(uuid,text,bigint,date,text,text,uuid[],text)','EXECUTE'),'anonymous receipt posting denied');
SELECT ok(NOT has_function_privilege('authenticated','public.credit_final_invoice_variance_v1(uuid,text)','EXECUTE'),'variance credit held pending activation review');
SELECT ok(NOT has_function_privilege('authenticated','public.get_pi_open_balance_minor_v1(uuid)','EXECUTE'),'balance helper is internal');
SELECT ok(has_function_privilege('authenticated','public.list_finance_receipts_v1(uuid)','EXECUTE'),'Finance read granted subject to actor authorization');
SELECT ok(NOT has_function_privilege('anon','public.list_finance_receipts_v1(uuid)','EXECUTE'),'receipt list not public');

-- Posting runs through the existing governed authorities and never writes order_payments itself.
SELECT ok(pg_get_functiondef('public.post_finance_receipt_v1(uuid,text,bigint,date,text,text,uuid[],text)'::regprocedure) LIKE '%record_order_payment_proof_v1%' AND pg_get_functiondef('public.post_finance_receipt_v1(uuid,text,bigint,date,text,text,uuid[],text)'::regprocedure) LIKE '%verify_order_payment_v1%','recording and verification go through the payment authority');
SELECT ok(pg_get_functiondef('public.post_finance_receipt_v1(uuid,text,bigint,date,text,text,uuid[],text)'::regprocedure) NOT LIKE '%INSERT INTO public.order_payments%','no direct order_payments writes');
SELECT ok(pg_get_functiondef('public.post_finance_receipt_v1(uuid,text,bigint,date,text,text,uuid[],text)'::regprocedure) LIKE '%record_wallet_entry_v1%','excess goes through the wallet authority');
SELECT ok(pg_get_functiondef('public.post_finance_receipt_v1(uuid,text,bigint,date,text,text,uuid[],text)'::regprocedure) LIKE '%assert_credit_actor_v1%','Finance actor and AAL2 step-up enforced');
SELECT ok(pg_get_functiondef('public.post_finance_receipt_v1(uuid,text,bigint,date,text,text,uuid[],text)'::regprocedure) LIKE '%FOR UPDATE OF i%' AND pg_get_functiondef('public.post_finance_receipt_v1(uuid,text,bigint,date,text,text,uuid[],text)'::regprocedure) LIKE '%wallet-company:%','invoices locked in allocation order and serialised with the wallet');
SELECT ok(pg_get_functiondef('public.post_finance_receipt_v1(uuid,text,bigint,date,text,text,uuid[],text)'::regprocedure) LIKE '%FINANCE_RECEIPT_DUPLICATE_REFERENCE%','duplicate bank receipts rejected across rails');
SELECT ok(pg_get_functiondef('public.post_finance_receipt_v1(uuid,text,bigint,date,text,text,uuid[],text)'::regprocedure) NOT ILIKE '%refund%','posting contains no refund path');
SELECT ok(pg_get_functiondef('public.get_order_payment_facts_v1(uuid)'::regprocedure) LIKE '%final_invoice_variance_credits%','coverage is net of variance already moved to wallet');

-- Fixtures: one staff user, one company.
INSERT INTO auth.users (id, email) VALUES ('e2000000-0000-4000-8000-000000000001','oa-fin-receipt-poster@example.invalid');
INSERT INTO public.companies(id,business_name,status) VALUES ('e2000000-0000-4000-8000-0000000000c1','OA FIN PAY 002 receipt fixture','active');
INSERT INTO public.finance_receipts(id,company_id,bank_reference,bank_reference_key,amount_minor,received_on,proof_evidence_reference,verification_evidence_reference,applied_minor,wallet_credit_minor,request_key,posted_by)
VALUES ('e2000000-0000-4000-8000-0000000000a1','e2000000-0000-4000-8000-0000000000c1','UTR000111222','utr000111222',100000,'2026-12-10','private/proof-r1','private/ver-r1',100000,0,'fixture-receipt-key-0001','e2000000-0000-4000-8000-000000000001');
SELECT is((SELECT auto_refund_minor FROM public.finance_receipts WHERE id='e2000000-0000-4000-8000-0000000000a1'),0::bigint,'auto refund is structurally zero');
SELECT throws_ok($$INSERT INTO public.finance_receipts(id,company_id,bank_reference,bank_reference_key,amount_minor,received_on,proof_evidence_reference,verification_evidence_reference,applied_minor,wallet_credit_minor,request_key,posted_by) VALUES (gen_random_uuid(),'e2000000-0000-4000-8000-0000000000c1','UTR000333444','utr000333444',100000,'2026-12-10','private/proof-r2','private/ver-r2',60000,10000,'fixture-receipt-key-0002','e2000000-0000-4000-8000-000000000001')$$,'23514',NULL,'applied plus wallet must equal the receipt');
SELECT throws_ok($$INSERT INTO public.finance_receipts(id,company_id,bank_reference,bank_reference_key,amount_minor,received_on,proof_evidence_reference,verification_evidence_reference,applied_minor,wallet_credit_minor,auto_refund_minor,request_key,posted_by) VALUES (gen_random_uuid(),'e2000000-0000-4000-8000-0000000000c1','UTR000555666','utr000555666',100000,'2026-12-10','private/proof-r3','private/ver-r3',100000,0,1,'fixture-receipt-key-0003','e2000000-0000-4000-8000-000000000001')$$,'23514',NULL,'an automatic refund cannot be recorded');
SELECT throws_ok($$INSERT INTO public.finance_receipts(id,company_id,bank_reference,bank_reference_key,amount_minor,received_on,proof_evidence_reference,verification_evidence_reference,applied_minor,wallet_credit_minor,request_key,posted_by) VALUES (gen_random_uuid(),'e2000000-0000-4000-8000-0000000000c1','UTR000777888','utr000777888',100000,'2026-12-10','private/proof-r4','private/ver-r4',90000,10000,'fixture-receipt-key-0004','e2000000-0000-4000-8000-000000000001')$$,'23514',NULL,'wallet credit needs its ledger entry');
SELECT throws_ok($$INSERT INTO public.finance_receipts(id,company_id,bank_reference,bank_reference_key,amount_minor,received_on,proof_evidence_reference,verification_evidence_reference,applied_minor,wallet_credit_minor,request_key,posted_by) VALUES (gen_random_uuid(),'e2000000-0000-4000-8000-0000000000c1','utr000111222','utr000111222',50000,'2026-12-11','private/proof-r5','private/ver-r5',50000,0,'fixture-receipt-key-0005','e2000000-0000-4000-8000-000000000001')$$,'23505',NULL,'one bank reference is recognised once, case-insensitively');
SELECT throws_ok($$UPDATE public.finance_receipts SET amount_minor=1 WHERE id='e2000000-0000-4000-8000-0000000000a1'$$,'55000','FINANCE_RECEIPT_IMMUTABLE','receipts cannot be rewritten');
SELECT throws_ok($$DELETE FROM public.finance_receipts WHERE id='e2000000-0000-4000-8000-0000000000a1'$$,'55000','FINANCE_RECEIPT_IMMUTABLE','receipts cannot be deleted');
-- Coverage arithmetic: variance moved to wallet is netted out of effective coverage exactly once whoever funded the invoice.
SELECT ok(NOT has_function_privilege('authenticated','public.invoice_wallet_coverage_net_v1(numeric,numeric,numeric,numeric)','EXECUTE') AND NOT has_function_privilege('authenticated','public.invoice_cash_coverage_net_v1(numeric,numeric,numeric)','EXECUTE'),'coverage helpers are internal');
SELECT is((public.invoice_cash_coverage_net_v1(100,0,20), public.invoice_wallet_coverage_net_v1(100,0,20,0)), (80::numeric, 0::numeric),'bank-funded surplus is subtracted from cash once');
SELECT is((public.invoice_cash_coverage_net_v1(0,0,20), public.invoice_wallet_coverage_net_v1(0,0,20,100)), (0::numeric, 80::numeric),'wallet-funded surplus is subtracted from wallet, so INR 100 against INR 80 covers INR 80');
SELECT is((public.invoice_cash_coverage_net_v1(50,0,20), public.invoice_wallet_coverage_net_v1(50,0,20,50)), (30::numeric, 50::numeric),'mixed funding subtracts the credit once, from cash first');
SELECT is((public.invoice_cash_coverage_net_v1(100,100,0), public.invoice_wallet_coverage_net_v1(100,100,0,0)), (0::numeric, 0::numeric),'a fully reversed receipt leaves no coverage');
SELECT ok(pg_get_functiondef('public.post_finance_receipt_v1(uuid,text,bigint,date,text,text,uuid[],text)'::regprocedure) LIKE '%v_allocation_ref%' AND pg_get_functiondef('public.post_finance_receipt_v1(uuid,text,bigint,date,text,text,uuid[],text)'::regprocedure) LIKE '%verified_reference%','allocation identity independent from original verified bank reference');
SELECT ok(pg_get_functiondef('public.verify_order_payment_v1(uuid,numeric,text,text,text,text,text,uuid)'::regprocedure) LIKE '%finance-receipt-reference:%' AND pg_get_functiondef('public.verify_order_payment_v1(uuid,numeric,text,text,text,text,text,uuid)'::regprocedure) LIKE '%finance_receipts r WHERE split_part(r.bank_reference_key, ''#'', 1) = v_bank_key%','legacy verification shares the receipt identity lock and rejects already recognized funds');
SELECT ok(position('lock_finance_dispatch_eligibility_company_v1' in pg_get_functiondef('public.verify_order_payment_v1(uuid,numeric,text,text,text,text,text,uuid)'::regprocedure)) BETWEEN 1 AND position('order-payment-verify:' in pg_get_functiondef('public.verify_order_payment_v1(uuid,numeric,text,text,text,text,text,uuid)'::regprocedure)),'verification takes the receipt company lock before payment locks');
SELECT ok(pg_get_functiondef('public.verify_order_payment_v1(uuid,numeric,text,text,text,text,text,uuid)'::regprocedure) LIKE '%ARRAY[lower(nullif(btrim(v_payment.reference_no)%' AND pg_get_functiondef('public.verify_order_payment_v1(uuid,numeric,text,text,text,text,text,uuid)'::regprocedure) LIKE '%FOREACH v_bank_key IN ARRAY%','both submitted and verified bank identities checked in sorted lock order');
SELECT ok(pg_get_functiondef('public.verify_order_payment_v1(uuid,numeric,text,text,text,text,text,uuid)'::regprocedure) LIKE '%IF v_company_id IS NOT NULL THEN%' AND pg_get_functiondef('public.verify_order_payment_v1(uuid,numeric,text,text,text,text,text,uuid)'::regprocedure) LIKE '%assert_order_payment_binding_v1%','historical companyless payments retain governed binding verification');
SELECT ok(pg_get_functiondef('public.verify_order_payment_v1(uuid,numeric,text,text,text,text,text,uuid)'::regprocedure) LIKE '%split_part(k, ''#'', 1)%' AND pg_get_functiondef('public.post_finance_receipt_v1(uuid,text,bigint,date,text,text,uuid[],text)'::regprocedure) LIKE '%split_part(v_key, ''#'', 1)%','receipt and verifier serialize on the same original bank identity');
SELECT has_index('public','order_payments','order_payments_reference_identity_idx','normalized submitted reference indexed');
SELECT has_index('public','order_payments','order_payments_verified_reference_identity_idx','normalized verified reference indexed');
SELECT has_index('public','finance_receipts','finance_receipts_bank_identity_idx','normalized receipt identity indexed');
SELECT * FROM finish();
ROLLBACK;
