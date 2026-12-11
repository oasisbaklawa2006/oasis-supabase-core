-- Contract for migration 20261211130000_oa_fin_pay_002_offline_custody_cheque_cash_guard.sql.
-- Offline custody, cheque realization / dishonour reversal and the atomic cash guardrail.
-- Contract checks plus disposable behavioral fixtures; all writes roll back.
BEGIN;
SELECT plan(63);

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
SELECT has_table('public','finance_dispatch_cheque_invalidations','cheque failure invalidates affected grants');
SELECT ok(NOT has_table_privilege('authenticated','public.finance_dispatch_cheque_invalidations','INSERT') AND NOT has_table_privilege('service_role','public.finance_dispatch_cheque_invalidations','INSERT'),'invalidation records internal only');
SELECT ok(pg_get_functiondef('public.dishonour_offline_cheque_v1(uuid,text,text,text)'::regprocedure) LIKE '%INSERT INTO public.finance_dispatch_cheque_invalidations%' AND position('INSERT INTO public.finance_dispatch_cheque_invalidations' in pg_get_functiondef('public.dishonour_offline_cheque_v1(uuid,text,text,text)'::regprocedure)) < position('IF v_hold IS NOT NULL' in pg_get_functiondef('public.dishonour_offline_cheque_v1(uuid,text,text,text)'::regprocedure)),'both held and completed dishonours invalidate existing grants');
SELECT ok(pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure) LIKE '%OFFLINE_COLLECTION_HANDOVER_REFERENCE_REQUIRED%' AND pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure) LIKE '%v_bank_ref := v_deposit%','in-hand cash uses verified handover identity rather than declaration UUID');
SELECT ok(pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure) LIKE '%cash-transaction:%' AND pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure) LIKE '%WHERE order_id = v_d.order_id AND state IN%' AND pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure) NOT LIKE '%WHERE payer_identity_key = v_payer AND order_id%','transaction cap includes every payer under the transaction lock');
SELECT ok(NOT public.cash_aggregate_eligible_minor_v1(11000000,0,11000000,0,true) AND NOT public.cash_aggregate_eligible_minor_v1(11000000,0,0,0,false),'two payer transaction breach and incomplete event fail closed');
SELECT ok(pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure) LIKE '%(v_replay->>''cash_reference_key'') IS DISTINCT FROM lower(v_deposit)%' AND pg_get_functiondef('public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)'::regprocedure) LIKE '%''cash_reference_key'',lower(v_deposit)%','cash replay rejects changed verified handover or deposit identity');
SELECT has_table('public','finance_receipt_recoveries','immutable recovery ledger exists');
SELECT ok(NOT has_table_privilege('authenticated','public.finance_receipt_recoveries','INSERT') AND NOT has_table_privilege('service_role','public.finance_receipt_recoveries','INSERT'),'recovery writes are internal');
SELECT ok(NOT has_function_privilege('authenticated','public.reconcile_dishonour_hold_v1(uuid,text,bigint,date,text,text,text)','EXECUTE') AND NOT has_function_privilege('anon','public.reconcile_dishonour_hold_v1(uuid,text,bigint,date,text,text,text)','EXECUTE') AND NOT has_function_privilege('service_role','public.reconcile_dishonour_hold_v1(uuid,text,bigint,date,text,text,text)','EXECUTE'),'reconciliation held for activation');
SELECT ok(pg_get_functiondef('public.reconcile_dishonour_hold_v1(uuid,text,bigint,date,text,text,text)'::regprocedure) LIKE '%assert_credit_actor_v1%' AND pg_get_functiondef('public.reconcile_dishonour_hold_v1(uuid,text,bigint,date,text,text,text)'::regprocedure) LIKE '%v_actor=v_hold_actor%','independent AAL2 Finance authority');
SELECT ok(pg_get_functiondef('public.reconcile_dishonour_hold_v1(uuid,text,bigint,date,text,text,text)'::regprocedure) LIKE '%p_amount_minor IS DISTINCT FROM v_receipt.amount_minor%' AND pg_get_functiondef('public.reconcile_dishonour_hold_v1(uuid,text,bigint,date,text,text,text)'::regprocedure) LIKE '%finance_receipt_reversals%','full unreversed shortfall required');
SELECT ok(pg_get_functiondef('public.verify_order_payment_v1(uuid,numeric,text,text,text,text,text,uuid)'::regprocedure) LIKE '%finance_receipt_recoveries%' AND pg_get_functiondef('public.post_finance_receipt_v1(uuid,text,bigint,date,text,text,uuid[],text)'::regprocedure) LIKE '%finance_receipt_recoveries%','recovery identity cannot be posted again across rails');
SELECT ok(pg_get_functiondef('public.reconcile_dishonour_hold_v1(uuid,text,bigint,date,text,text,text)'::regprocedure) NOT LIKE '%record_wallet_entry_v1%' AND pg_get_functiondef('public.reconcile_dishonour_hold_v1(uuid,text,bigint,date,text,text,text)'::regprocedure) NOT LIKE '%post_finance_receipt_v1%' AND pg_get_functiondef('public.reconcile_dishonour_hold_v1(uuid,text,bigint,date,text,text,text)'::regprocedure) LIKE '%dishonour_reconciled%','recovery event without duplicate allocation or credit');
SELECT ok(pg_get_functiondef('public.dishonour_offline_cheque_v1(uuid,text,text,text)'::regprocedure) LIKE '%OFFLINE_COLLECTION_ALREADY_RECONCILED%','old dishonour cannot reopen reconciled hold');
-- The test owner seeds historical fixtures using replica mode, just as the
-- dispatch-ready authority tests do; all real RPCs run with triggers restored.
SELECT lives_ok($cash$
DO $test$
DECLARE
  a uuid := 'e6130000-0000-4000-8000-000000000001';
  d uuid := 'e6130000-0000-4000-8000-000000000002';
  c uuid := 'e6130000-0000-4000-8000-000000000010';
  o uuid := 'e6130000-0000-4000-8000-000000000020';
  pi uuid := 'e6130000-0000-4000-8000-000000000030';
  cv uuid := 'e6130000-0000-4000-8000-000000000040';
  first_cash uuid := 'e6130000-0000-4000-8000-000000000050';
  second_cash uuid := 'e6130000-0000-4000-8000-000000000051';
  unknown_cash uuid := 'e6130000-0000-4000-8000-000000000052';
  backdated_cash uuid := 'e6130000-0000-4000-8000-000000000053';
  future_cash uuid := 'e6130000-0000-4000-8000-000000000054';
  result jsonb;
BEGIN
  SET LOCAL session_replication_role = replica;
  INSERT INTO auth.users(id,email) VALUES(a,'oa-cash-review@test.invalid'),(d,'oa-cash-declarer@test.invalid');
  INSERT INTO public.users(id,role,name,is_active) VALUES(a,'FINANCE_HEAD','Cash reviewer',true);
  INSERT INTO public.companies(id,business_name,status) VALUES(c,'OA cash fixture','active');
  INSERT INTO public.orders(id,company_id,order_number,order_origin,tracking_token,status)
    VALUES(o,c,'OA-CASH-FIXTURE','MANUAL','oa-cash-fixture','confirmed');
  INSERT INTO public.offline_collection_declarations(id,company_id,order_id,pi_id,commercial_version_id,mode,
    amount_minor,currency,evidence_reference,declared_reference,declared_occurred_at,declared_details,declared_by,request_key)
  SELECT x,c,o,pi,cv,'branch_cash',11000000,'INR',c::text||'/'||x::text,'fixture-cash',
    CASE WHEN x=backdated_cash THEN statement_timestamp()-interval '1 day' WHEN x=future_cash THEN statement_timestamp()+interval '1 day' ELSE statement_timestamp() END,
    '{"branch":"fixture","depositor_reference":"fixture"}'::jsonb,d,'cash-fixture-'||x::text
  FROM unnest(ARRAY[first_cash,second_cash,unknown_cash,backdated_cash,future_cash]) AS u(x);
  INSERT INTO public.cash_collection_ledger(declaration_id,company_id,order_id,payer_identity_key,event_determination,
    collected_on,amount_minor,state)
  VALUES(first_cash,c,o,'payer-first','no_event',(statement_timestamp() AT TIME ZONE 'Asia/Kolkata')::date,11000000,'received');
  INSERT INTO storage.objects(bucket_id,name,owner_id)
  VALUES('offline-collection-proofs',c::text||'/'||second_cash::text,d::text),
        ('offline-collection-proofs',c::text||'/'||unknown_cash::text,d::text),
        ('offline-collection-proofs',c::text||'/'||backdated_cash::text,d::text),
        ('offline-collection-proofs',c::text||'/'||future_cash::text,d::text);
  SET LOCAL session_replication_role = default;
  PERFORM set_config('request.jwt.claims',json_build_object('sub',a::text,'role','authenticated','aal','aal2')::text,true);
  result:=public.review_offline_cash_v1(unknown_cash,'verify','fixture unknown','verified evidence','cash-unknown-event-key','payer-third',NULL,false,'CASH-UNKNOWN-001');
  IF result->>'state'<>'cash_exception' OR result->>'hold_reason'<>'OFFLINE_COLLECTION_EVENT_DETERMINATION_REQUIRED' THEN
    RAISE EXCEPTION 'unknown event not blocked: %',result;
  END IF;
  result:=public.review_offline_cash_v1(second_cash,'verify','fixture cap','verified evidence','cash-cross-payer-key','payer-second',NULL,true,'CASH-SECOND-001');
  IF result->>'state'<>'cash_exception' OR result->>'blocked'<>'true' THEN
    RAISE EXCEPTION 'second payer not blocked: %',result;
  END IF;
  result:=public.review_offline_cash_v1(backdated_cash,'verify','fixture prior day','verified evidence','cash-prior-date-key','payer-first',NULL,true,'CASH-PRIOR-001');
  IF result->>'state'<>'cash_exception' OR result->>'hold_reason'<>'OFFLINE_COLLECTION_DATE_VERIFICATION_REQUIRED' THEN
    RAISE EXCEPTION 'backdated cash not blocked: %',result;
  END IF;
  result:=public.review_offline_cash_v1(future_cash,'verify','fixture future day','verified evidence','cash-future-date-key','payer-first',NULL,true,'CASH-FUTURE-001');
  IF result->>'state'<>'cash_exception' OR result->>'hold_reason'<>'OFFLINE_COLLECTION_DATE_VERIFICATION_REQUIRED' THEN
    RAISE EXCEPTION 'future cash not blocked: %',result;
  END IF;
  IF EXISTS(SELECT 1 FROM public.cash_collection_ledger WHERE declaration_id IN (second_cash,unknown_cash,backdated_cash,future_cash))
    OR EXISTS(SELECT 1 FROM public.finance_receipts WHERE company_id=c)
    OR (SELECT count(*) FROM public.offline_collection_events WHERE declaration_id IN(second_cash,unknown_cash,backdated_cash,future_cash) AND action='cash_blocked')<>4 THEN
    RAISE EXCEPTION 'blocked cash changed ledger or lacks audit';
  END IF;
END;
$test$;
$cash$,'actual cash review blocks unknown event, cross-payer cap breach and backdated/future declarations without posting');

SELECT lives_ok($recover$
DO $test$
DECLARE
  poster uuid := 'e6140000-0000-4000-8000-000000000001';
  reviewer uuid := 'e6140000-0000-4000-8000-000000000002';
  c uuid := 'e6140000-0000-4000-8000-000000000010';
  o uuid := 'e6140000-0000-4000-8000-000000000020';
  pi uuid := 'e6140000-0000-4000-8000-000000000030';
  cv uuid := 'e6140000-0000-4000-8000-000000000040';
  d uuid := 'e6140000-0000-4000-8000-000000000050';
  r uuid := 'e6140000-0000-4000-8000-000000000060';
  fi uuid := 'e6140000-0000-4000-8000-000000000070';
  pay uuid := 'e6140000-0000-4000-8000-000000000080';
  wallet uuid := 'e6140000-0000-4000-8000-000000000090';
  old_grant uuid := 'e6140000-0000-4000-8000-0000000000a0';
  new_grant uuid := 'e6140000-0000-4000-8000-0000000000a1';
  result jsonb;
BEGIN
  SET LOCAL session_replication_role = replica;
  INSERT INTO auth.users(id,email) VALUES(poster,'oa-hold-poster@test.invalid'),(reviewer,'oa-hold-reviewer@test.invalid');
  INSERT INTO public.users(id,role,name,is_active) VALUES(poster,'FINANCE_HEAD','Hold poster',true),(reviewer,'FINANCE_HEAD','Recovery reviewer',true);
  INSERT INTO public.companies(id,business_name,status) VALUES(c,'OA recovery fixture','active');
  INSERT INTO public.orders(id,company_id,order_number,order_origin,tracking_token,status)
    VALUES(o,c,'OA-RECOVERY-FIXTURE','MANUAL','oa-recovery-fixture','confirmed');
  INSERT INTO public.offline_collection_declarations(id,company_id,order_id,pi_id,commercial_version_id,mode,
    amount_minor,currency,evidence_reference,declared_reference,declared_occurred_at,declared_details,declared_by,request_key)
  VALUES(d,c,o,pi,cv,'cheque_dd',10000,'INR','fixture/cheque','fixture-cheque',statement_timestamp(),'{}',poster,'recovery-declaration-key');
  INSERT INTO public.finance_receipts(id,company_id,bank_reference,bank_reference_key,amount_minor,received_on,
    proof_evidence_reference,verification_evidence_reference,applied_minor,wallet_credit_minor,request_key,posted_by)
  VALUES(r,c,'ORIGINAL-CHEQUE-001','original-cheque-001',10000,current_date,'fixture','fixture',10000,0,'recovery-receipt-key',poster);
  INSERT INTO public.finance_receipt_allocations(receipt_id,line_no,order_id,proforma_invoice_id,payment_id,allocated_minor,basis)
    VALUES(r,1,o,pi,pay,10000,'selected');
  INSERT INTO public.final_invoice_variance_credits(final_invoice_id,company_id,proforma_invoice_id,amount_minor,wallet_entry_id,request_key,credited_by)
    VALUES(fi,c,pi,1000,wallet,'recovery-variance-key',poster);
  INSERT INTO public.offline_collection_workflow(declaration_id,company_id,state,receipt_id) VALUES(d,c,'realized',r);
  INSERT INTO public.finance_clearance_events(id,order_id,company_id,proforma_invoice_id,commercial_version_id,clearance_type,decision,
    commercial_value,required_advance,verified_payment_amount,wallet_applied_amount,approved_credit_amount,covered_amount,reason,evidence_reference,
    actor_id,actor_role,source_channel,source_reference,correlation_id,idempotency_key,facts_snapshot,created_at)
  VALUES(old_grant,o,c,pi,cv,'DISPATCH','GRANTED',100,0,100,0,0,100,'fixture','fixture',poster,'FINANCE_HEAD','FINANCE',fi::text,
    'oa-recovery-old','oa-recovery-old-key','{}',statement_timestamp()-interval '1 minute');
  SET LOCAL session_replication_role = default;
  PERFORM set_config('request.jwt.claims',json_build_object('sub',poster::text,'role','authenticated','aal','aal2')::text,true);
  result:=public.dishonour_offline_cheque_v1(d,'fixture dishonour','bank return','recovery-hold-event-key');
  IF result->>'hold_reason'<>'VARIANCE_ALREADY_CREDITED' OR result->>'state'<>'dishonour_hold' THEN RAISE EXCEPTION 'expected held variance: %',result; END IF;
  BEGIN
    PERFORM public.reconcile_dishonour_hold_v1(d,'REPLACEMENT-001',10000,current_date,'replacement','bank evidence','recovery-replace-key');
    RAISE EXCEPTION 'self recovery accepted';
  EXCEPTION WHEN insufficient_privilege THEN
    IF SQLERRM<>'OFFLINE_COLLECTION_INDEPENDENT_REVIEW_REQUIRED' THEN RAISE; END IF;
  END;
  PERFORM set_config('request.jwt.claims',json_build_object('sub',reviewer::text,'role','authenticated','aal','aal1')::text,true);
  BEGIN
    PERFORM public.reconcile_dishonour_hold_v1(d,'REPLACEMENT-001',10000,current_date,'replacement','bank evidence','recovery-replace-key');
    RAISE EXCEPTION 'AAL1 recovery accepted';
  EXCEPTION WHEN insufficient_privilege THEN
    IF SQLERRM<>'CREDIT_AAL2_REQUIRED' THEN RAISE; END IF;
  END;
  PERFORM set_config('request.jwt.claims',json_build_object('sub',reviewer::text,'role','authenticated','aal','aal2')::text,true);
  BEGIN
    PERFORM public.reconcile_dishonour_hold_v1(d,'REPLACEMENT-001',9999,current_date,'replacement','bank evidence','recovery-replace-key');
    RAISE EXCEPTION 'partial recovery accepted';
  EXCEPTION WHEN invalid_parameter_value THEN
    IF SQLERRM<>'OFFLINE_COLLECTION_FULL_REPLACEMENT_REQUIRED' THEN RAISE; END IF;
  END;
  BEGIN
    PERFORM public.reconcile_dishonour_hold_v1(d,'ORIGINAL-CHEQUE-001#1',10000,current_date,'replacement','bank evidence','recovery-replace-key');
    RAISE EXCEPTION 'duplicate recovery accepted';
  EXCEPTION WHEN unique_violation THEN
    IF SQLERRM<>'FINANCE_RECEIPT_DUPLICATE_REFERENCE' THEN RAISE; END IF;
  END;
  result:=public.reconcile_dishonour_hold_v1(d,'REPLACEMENT-001',10000,current_date,'replacement','bank evidence','recovery-replace-key');
  IF result->>'reconciled'<>'true' OR result->>'state'<>'dishonoured' THEN RAISE EXCEPTION 'recovery failed: %',result; END IF;
  result:=public.reconcile_dishonour_hold_v1(d,'REPLACEMENT-001',10000,current_date,'replacement','bank evidence','recovery-replace-key');
  IF result->>'already_applied'<>'true' THEN RAISE EXCEPTION 'exact retry did not replay'; END IF;
  BEGIN
    PERFORM public.reconcile_dishonour_hold_v1(d,'REPLACEMENT-002',10000,current_date,'replacement','bank evidence','recovery-replace-key');
    RAISE EXCEPTION 'changed recovery replay accepted';
  EXCEPTION WHEN unique_violation THEN
    IF SQLERRM<>'OFFLINE_COLLECTION_IDEMPOTENCY_CONFLICT' THEN RAISE; END IF;
  END;
  IF (SELECT count(*) FROM public.finance_receipt_recoveries WHERE receipt_id=r AND amount_minor=10000)<>1
     OR (SELECT count(*) FROM public.finance_receipt_allocations WHERE receipt_id=r)<>1
     OR (SELECT count(*) FROM public.finance_receipts WHERE company_id=c)<>1
     OR (SELECT amount_minor FROM public.final_invoice_variance_credits WHERE final_invoice_id=fi) IS DISTINCT FROM 1000::bigint
     OR EXISTS(SELECT 1 FROM public.finance_receipt_reversals WHERE receipt_id=r)
     OR NOT EXISTS(SELECT 1 FROM public.finance_dispatch_cheque_invalidations WHERE clearance_event_id=old_grant)
     OR (SELECT state FROM public.offline_collection_workflow WHERE declaration_id=d) IS DISTINCT FROM 'dishonoured' THEN
    RAISE EXCEPTION 'recovery changed original accounting or grant';
  END IF;
  -- A new grant may be evaluated, but the invalidated grant stays invalid.
  BEGIN
    PERFORM public.assert_gate_financial_funding_v1(o,old_grant);
    RAISE EXCEPTION 'invalidated grant revived';
  EXCEPTION WHEN SQLSTATE '55000' THEN
    IF SQLERRM<>'FINANCE_DISPATCH_CHEQUE_CLEARANCE_INVALIDATED' THEN RAISE; END IF;
  END;
  SET LOCAL session_replication_role = replica;
  INSERT INTO public.finance_clearance_events(id,order_id,company_id,proforma_invoice_id,commercial_version_id,clearance_type,decision,
    commercial_value,required_advance,verified_payment_amount,wallet_applied_amount,approved_credit_amount,covered_amount,reason,evidence_reference,
    actor_id,actor_role,source_channel,source_reference,correlation_id,idempotency_key,facts_snapshot,created_at)
  VALUES(new_grant,o,c,pi,cv,'DISPATCH','GRANTED',100,0,100,0,0,100,'fixture','fixture',reviewer,'FINANCE_HEAD','FINANCE',fi::text,
    'oa-recovery-new','oa-recovery-new-key','{}',statement_timestamp());
  SET LOCAL session_replication_role = default;
  PERFORM public.assert_gate_financial_funding_v1(o,new_grant);
END;
$test$;
$recover$,'actual variance hold recovery requires independent AAL2 exact new funds, replays safely, preserves immutable accounting and rejects old grant');
SELECT * FROM finish();
ROLLBACK;
