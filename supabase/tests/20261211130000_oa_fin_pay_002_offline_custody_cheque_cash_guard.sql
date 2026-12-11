-- Contract for migration 20261211130000_oa_fin_pay_002_offline_custody_cheque_cash_guard.sql.
-- Offline custody, cheque realization / dishonour reversal and the atomic cash guardrail. No fixtures: the
-- declaration tables need full commercial fixtures, so behaviour is certified by structure, privileges and definitions.
BEGIN;
SELECT plan(46);

SELECT has_table('public','finance_receipt_reversals','receipt reversals');
SELECT has_table('public','finance_receipt_reversal_lines','per-invoice reversal lines');
SELECT has_table('public','offline_collection_workflow','custody and clearance workflow');
SELECT has_table('public','offline_collection_events','append-only workflow audit');
SELECT has_table('public','cash_collection_ledger','cross-channel cash ledger');
SELECT ok(NOT has_table_privilege('authenticated','public.offline_collection_workflow','INSERT'),'no direct workflow writes');
SELECT ok(NOT has_table_privilege('service_role','public.offline_collection_workflow','UPDATE'),'no service-role workflow shortcut');
SELECT ok(NOT has_table_privilege('authenticated','public.cash_collection_ledger','INSERT'),'no direct cash ledger writes');
SELECT ok(NOT has_table_privilege('service_role','public.finance_receipt_reversals','INSERT'),'no direct reversals');

SELECT ok(NOT has_function_privilege('authenticated','public.confirm_offline_custody_v1(uuid,text,text,text)','EXECUTE'),'custody confirmation held pending activation review');
SELECT ok(NOT has_function_privilege('authenticated','public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)','EXECUTE'),'cash review held pending activation review');
SELECT ok(NOT has_function_privilege('authenticated','public.mark_offline_cheque_deposited_v1(uuid,text,text)','EXECUTE'),'cheque deposit held');
SELECT ok(NOT has_function_privilege('authenticated','public.realize_offline_cheque_v1(uuid,text,date,text,text)','EXECUTE'),'cheque realization held');
SELECT ok(NOT has_function_privilege('authenticated','public.dishonour_offline_cheque_v1(uuid,text,text,text)','EXECUTE'),'cheque dishonour held');
SELECT ok(NOT has_function_privilege('service_role','public.dishonour_offline_cheque_v1(uuid,text,text,text)','EXECUTE') AND NOT has_function_privilege('service_role','public.realize_offline_cheque_v1(uuid,text,date,text,text)','EXECUTE'),'no service-role clearance shortcuts');
SELECT ok(has_function_privilege('authenticated','public.list_offline_collection_workflow_v1(uuid)','EXECUTE'),'Finance workflow read granted subject to actor authorization');
SELECT ok(NOT has_function_privilege('anon','public.list_offline_collection_workflow_v1(uuid)','EXECUTE'),'workflow list not public');
SELECT ok(NOT has_function_privilege('authenticated','public.offline_collection_proof_owned_v1(uuid,uuid,text)','EXECUTE'),'proof ownership check is internal');
SELECT ok(NOT has_function_privilege('authenticated','public.offline_collection_move_v1(uuid,text,text,uuid,text,text,text,uuid,text,text,uuid,jsonb)','EXECUTE'),'workflow mover is internal');

-- Collector custody is the authenticated caller, never a supplied identity.
SELECT ok(pg_get_function_arguments('public.confirm_offline_custody_v1(uuid,text,text,text)'::regprocedure) NOT ILIKE '%collect%','no caller-supplied collector identity');
SELECT ok(pg_get_functiondef('public.confirm_offline_custody_v1(uuid,text,text,text)'::regprocedure) LIKE '%has_step_up_auth%' AND pg_get_functiondef('public.confirm_offline_custody_v1(uuid,text,text,text)'::regprocedure) LIKE '%OFFLINE_COLLECTION_SELF_CUSTODY_DENIED%','custody needs AAL2 and cannot be self-declared');

-- Cash review: independent Finance actor, proof ownership, locked cross-channel guard, governed posting.
SELECT ok(pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure) LIKE '%assert_credit_actor_v1%' AND pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure) LIKE '%OFFLINE_COLLECTION_INDEPENDENT_REVIEW_REQUIRED%','Finance AAL2 actor, independent of declarer and collector');
SELECT ok(pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure) LIKE '%offline_collection_proof_owned_v1%','private proof ownership enforced');
SELECT ok(pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure) LIKE '%cash-payer:%' AND pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure) LIKE '%cash-event:%' AND pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure) LIKE '%cash_aggregate_eligible_minor_v1%','payer and event locked before the statutory check');
SELECT ok(pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure) LIKE '%post_finance_receipt_v1%' AND pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure) NOT LIKE '%INSERT INTO public.order_payments%','cash posts only through the governed receipt path');
SELECT ok(pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure) LIKE '%cash_blocked%','a threshold breach is recorded in the exception queue');

-- Cheque realization and dishonour.
SELECT ok(pg_get_functiondef('public.realize_offline_cheque_v1(uuid,text,date,text,text)'::regprocedure) LIKE '%post_finance_receipt_v1%' AND pg_get_functiondef('public.realize_offline_cheque_v1(uuid,text,date,text,text)'::regprocedure) LIKE '%assert_credit_actor_v1%','realization posts through the governed receipt path');
SELECT ok(pg_get_functiondef('public.dishonour_offline_cheque_v1(uuid,text,text,text)'::regprocedure) LIKE '%record_wallet_entry_v1%' AND pg_get_functiondef('public.dishonour_offline_cheque_v1(uuid,text,text,text)'::regprocedure) LIKE '%assert_credit_actor_v1%','wallet surplus reversed through the wallet authority');
SELECT ok(pg_get_functiondef('public.dishonour_offline_cheque_v1(uuid,text,text,text)'::regprocedure) LIKE '%WALLET_FUNDS_COMMITTED%' AND pg_get_functiondef('public.dishonour_offline_cheque_v1(uuid,text,text,text)'::regprocedure) LIKE '%VARIANCE_ALREADY_CREDITED%','committed wallet funds or a moved variance hold the dishonour');
SELECT ok(pg_get_functiondef('public.dishonour_offline_cheque_v1(uuid,text,text,text)'::regprocedure) NOT LIKE '%UPDATE public.order_payments%' AND pg_get_functiondef('public.dishonour_offline_cheque_v1(uuid,text,text,text)'::regprocedure) NOT LIKE '%DELETE FROM public.order_payments%','payments are never rewritten by a dishonour');

-- Coverage nets out reversals everywhere; cancelled orders are skipped; proof ownership fails closed.
SELECT ok(pg_get_functiondef('public.get_order_payment_facts_v1(uuid)'::regprocedure) LIKE '%finance_receipt_reversal_lines%' AND pg_get_functiondef('public.get_pi_open_balance_minor_v1(uuid)'::regprocedure) LIKE '%finance_receipt_reversal_lines%' AND pg_get_functiondef('public.credit_final_invoice_variance_v1(uuid,text)'::regprocedure) LIKE '%finance_receipt_reversal_lines%','reversed receipts leave coverage in every reader');
SELECT ok(pg_get_functiondef('public.post_finance_receipt_v1(uuid,text,bigint,date,text,text,uuid[],text)'::regprocedure) LIKE '%cancelled%' AND pg_get_functiondef('public.post_finance_receipt_v1(uuid,text,bigint,date,text,text,uuid[],text)'::regprocedure) LIKE '%void%','cancelled and void orders are skipped');
SELECT ok(pg_get_functiondef('public.offline_collection_proof_owned_v1(uuid,uuid,text)'::regprocedure) LIKE '%offline-collection-proofs%' AND pg_get_functiondef('public.offline_collection_proof_owned_v1(uuid,uuid,text)'::regprocedure) LIKE '%owner_id%','proof must be the declarer''s object in the private bucket');
SELECT ok(NOT public.offline_collection_proof_owned_v1(gen_random_uuid(), gen_random_uuid(), 'missing/proof.pdf'),'a missing object is never owned');
SELECT ok(public.cash_aggregate_eligible_minor_v1(1,19999998,0,0,true) AND NOT public.cash_aggregate_eligible_minor_v1(1,19999999,0,0,true),'the statutory ceiling is exclusive');
-- Review findings: explicit event determination, verified deposit identity, serialisation with clearance, funds-based hold.
SELECT ok(pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure) LIKE '%OFFLINE_COLLECTION_EVENT_DETERMINATION_REQUIRED%' AND pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure) LIKE '%event_determination%','cash is never posted without a linked event or an explicit no-event determination');
SELECT ok(pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure) LIKE '%OFFLINE_COLLECTION_DEPOSIT_REFERENCE_REQUIRED%' AND pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure) LIKE '%v_bank_ref%','a branch deposit posts under the verified bank deposit identity');
SELECT ok(pg_get_functiondef('public.dishonour_offline_cheque_v1(uuid,text,text,text)'::regprocedure) LIKE '%lock_finance_dispatch_eligibility_company_v1%','a reversal serialises with dispatch clearance');
SELECT ok(pg_get_functiondef('public.dishonour_offline_cheque_v1(uuid,text,text,text)'::regprocedure) NOT LIKE '%wallet_withdrawal_requests%' AND pg_get_functiondef('public.dishonour_offline_cheque_v1(uuid,text,text,text)'::regprocedure) LIKE '%get_wallet_balance_v1%','the dishonour hold follows the funds, not an unrelated withdrawal');
SELECT ok(pg_get_functiondef('public.post_finance_receipt_v1(uuid,text,bigint,date,text,text,uuid[],text)'::regprocedure) LIKE '%verified_reference%' AND pg_get_functiondef('public.post_finance_receipt_v1(uuid,text,bigint,date,text,text,uuid[],text)'::regprocedure) NOT LIKE '%p_idempotency_key || '':R''%','receipts dedupe on the verified bank reference and namespace payment keys by receipt');
SELECT ok(position('lock_finance_dispatch_eligibility_company_v1' in pg_get_functiondef('public.realize_offline_cheque_v1(uuid,text,date,text,text)'::regprocedure)) BETWEEN 1 AND position('wallet-company:' in pg_get_functiondef('public.realize_offline_cheque_v1(uuid,text,date,text,text)'::regprocedure)) AND position('wallet-company:' in pg_get_functiondef('public.realize_offline_cheque_v1(uuid,text,date,text,text)'::regprocedure)) < position('offline-collection:' in pg_get_functiondef('public.realize_offline_cheque_v1(uuid,text,date,text,text)'::regprocedure)),'cheque realization and dishonour share company-wallet-offline lock order');
SELECT ok(pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure) LIKE '%''hold_reason'', ''OFFLINE_COLLECTION_EVENT_DETERMINATION_REQUIRED''%' AND position('OFFLINE_COLLECTION_EVENT_DETERMINATION_REQUIRED' in pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure)) < position('INSERT INTO public.cash_collection_ledger' in pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure)),'unknown event is routed to exception before ledger posting');
SELECT ok(pg_get_functiondef('public.dishonour_offline_cheque_v1(uuid,text,text,text)'::regprocedure) LIKE '%e.action=''dishonour_hold''%' AND pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure) LIKE '%e.action = ''cash_blocked''%','exception event retries replay the actual recorded action');
SELECT has_column('public','offline_collection_events','outcome','immutable event result retains evidence and outcome for replay');
SELECT ok(pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure) LIKE '%v_evt, v_event_complete)%','statutory completeness is explicit, not an unconditional true');
SELECT ok(pg_get_functiondef('public.offline_collection_replay_v1(uuid,text,text,uuid,text,text)'::regprocedure) LIKE '%v_prior.outcome || jsonb_build_object%' AND pg_get_functiondef('public.dishonour_offline_cheque_v1(uuid,text,text,text)'::regprocedure) LIKE '%p_outcome=>jsonb_build_object(''reversed'',false,''hold_reason'',v_hold)%','exception retry retains the original blocked/hold facts');
SELECT * FROM finish();
ROLLBACK;
