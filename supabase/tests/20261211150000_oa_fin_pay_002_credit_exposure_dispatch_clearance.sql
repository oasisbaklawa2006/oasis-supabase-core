-- Contract for migration 20261211150000_oa_fin_pay_002_credit_exposure_dispatch_clearance.sql.
-- Due dates, atomic credit exposure reservation, dispatch clearance gate and the repayment review separation.
-- Structure, privileges and definitions only: the invoice and clearance tables need full commercial fixtures.
BEGIN;
SELECT plan(65);

SELECT has_table('public','finance_credit_exposure_rollout','credit gate rollout switch');
SELECT has_table('public','final_invoice_due_dates','authoritative invoice due dates');
SELECT has_table('public','credit_exposure_reservations','credit exposure reservations');
SELECT has_table('public','credit_policy_exceptions','governed overdue exceptions');
SELECT ok(NOT (SELECT enabled FROM public.finance_credit_exposure_rollout WHERE singleton),'credit gate disabled by default');
SELECT ok(NOT has_table_privilege('authenticated','public.finance_credit_exposure_rollout','UPDATE') AND NOT has_table_privilege('service_role','public.finance_credit_exposure_rollout','UPDATE'),'no role can switch the credit gate');
SELECT ok(NOT has_table_privilege('authenticated','public.credit_exposure_reservations','INSERT') AND NOT has_table_privilege('service_role','public.credit_exposure_reservations','UPDATE'),'no direct reservation writes');
SELECT ok(NOT has_table_privilege('authenticated','public.final_invoice_due_dates','INSERT'),'no direct due-date writes');
SELECT ok(NOT has_table_privilege('authenticated','public.credit_policy_exceptions','INSERT'),'no direct exception writes');

SELECT ok(NOT has_function_privilege('authenticated','public.reserve_credit_exposure_v1(uuid,text,text,text)','EXECUTE'),'reservation held pending activation review');
SELECT ok(NOT has_function_privilege('service_role','public.reserve_credit_exposure_v1(uuid,text,text,text)','EXECUTE'),'no service-role reservation shortcut');
SELECT ok(NOT has_function_privilege('authenticated','public.release_credit_exposure_v1(uuid,text)','EXECUTE'),'release held');
SELECT ok(NOT has_function_privilege('authenticated','public.set_final_invoice_due_date_v1(uuid,date,text,integer,text,text,text)','EXECUTE'),'due-date setting held');
SELECT ok(has_function_privilege('authenticated','public.list_credit_exposure_v1(uuid)','EXECUTE') AND NOT has_function_privilege('anon','public.list_credit_exposure_v1(uuid)','EXECUTE'),'Finance exposure read granted, not public');
SELECT ok(NOT has_function_privilege('authenticated','public.credit_exposure_company_v1(uuid)','EXECUTE') AND NOT has_function_privilege('authenticated','public.final_invoice_unpaid_receivable_minor_v1(uuid)','EXECUTE'),'exposure helpers are internal');

-- Reservation: Finance AAL2 actor, the dispatch clearance company lock, never-bypassable limit, governed overdue exception.
SELECT ok(pg_get_functiondef('public.reserve_credit_exposure_v1(uuid,text,text,text)'::regprocedure) LIKE '%assert_credit_actor_v1%','Finance AAL2 step-up on reservation');
SELECT ok(pg_get_functiondef('public.reserve_credit_exposure_v1(uuid,text,text,text)'::regprocedure) LIKE '%lock_finance_dispatch_eligibility_company_v1%' AND pg_get_functiondef('public.reserve_credit_exposure_v1(uuid,text,text,text)'::regprocedure) LIKE '%lock_finance_dispatch_eligibility_v1%','reservation takes the same locks as dispatch clearance');
SELECT ok(pg_get_functiondef('public.reserve_credit_exposure_v1(uuid,text,text,text)'::regprocedure) LIKE '%CREDIT_LIMIT_EXCEEDED%' AND pg_get_functiondef('public.reserve_credit_exposure_v1(uuid,text,text,text)'::regprocedure) LIKE '%CREDIT_NOT_SANCTIONED%','limit breach and unsanctioned credit refused');
SELECT ok(pg_get_functiondef('public.reserve_credit_exposure_v1(uuid,text,text,text)'::regprocedure) LIKE '%CREDIT_OVERDUE_BLOCK%' AND pg_get_functiondef('public.reserve_credit_exposure_v1(uuid,text,text,text)'::regprocedure) LIKE '%overdue_override%','overdue blocks unless a governed exception is recorded');
SELECT ok(position('CREDIT_LIMIT_EXCEEDED' in pg_get_functiondef('public.reserve_credit_exposure_v1(uuid,text,text,text)'::regprocedure)) BETWEEN 1 AND position('INSERT INTO public.credit_policy_exceptions' in pg_get_functiondef('public.reserve_credit_exposure_v1(uuid,text,text,text)'::regprocedure)),'the limit is checked before any exception can be recorded');

-- Credit is not repayment.
SELECT ok(pg_get_functiondef('public.final_invoice_unpaid_receivable_minor_v1(uuid)'::regprocedure) NOT LIKE '%credit_requests%','unpaid receivable ignores sanctioned credit');
SELECT ok(pg_get_functiondef('public.credit_exposure_for_invoice_v1(uuid,timestamptz)'::regprocedure) LIKE '%''credit_is_repayment'', false%','exposure facts state that credit is not repayment');
SELECT ok(pg_get_functiondef('public.get_company_repayment_review_v1(uuid)'::regprocedure) LIKE '%credit_is_repayment%' AND pg_get_functiondef('public.get_company_repayment_review_v1(uuid)'::regprocedure) LIKE '%q.gross_total-q.cash_verified-q.wallet_applied%','repayment review still excludes approved credit from repayment');
SELECT ok(pg_get_functiondef('public.get_company_repayment_review_v1(uuid)'::regprocedure) LIKE '%finance_receipt_reversal_lines%' AND pg_get_functiondef('public.get_company_repayment_review_v1(uuid)'::regprocedure) LIKE '%final_invoice_variance_credits%','repayment review nets reversals and moved variance');
SELECT ok(NOT has_function_privilege('anon','public.get_company_repayment_review_v1(uuid)','EXECUTE') AND has_function_privilege('authenticated','public.get_company_repayment_review_v1(uuid)','EXECUTE'),'repayment review grants preserved');

-- Settlement and clearance integration.
SELECT ok(pg_get_functiondef('public.get_final_settlement_facts_v1(uuid)'::regprocedure) LIKE '%credit_exposure%' AND pg_get_functiondef('public.get_final_settlement_facts_v1(uuid)'::regprocedure) LIKE '%settled_for_dispatch%' AND pg_get_functiondef('public.get_final_settlement_facts_v1(uuid)'::regprocedure) LIKE '%approved_credit_total%','settlement keeps its facts and adds credit exposure');
SELECT ok(pg_get_functiondef('public.decide_finance_dispatch_clearance_v1(uuid,text,text,text,text,text,uuid)'::regprocedure) LIKE '%FINANCE_DISPATCH_CLEARANCE_CREDIT_RESERVATION_REQUIRED%' AND pg_get_functiondef('public.decide_finance_dispatch_clearance_v1(uuid,text,text,text,text,text,uuid)'::regprocedure) LIKE '%FINANCE_DISPATCH_CLEARANCE_OVERDUE_BLOCK%' AND pg_get_functiondef('public.decide_finance_dispatch_clearance_v1(uuid,text,text,text,text,text,uuid)'::regprocedure) LIKE '%FINANCE_DISPATCH_CLEARANCE_CREDIT_LIMIT_EXCEEDED%','clearance requires a reservation and refuses overdue and limit breaches');
SELECT ok(pg_get_functiondef('public.decide_finance_dispatch_clearance_v1(uuid,text,text,text,text,text,uuid)'::regprocedure) LIKE '%finance_credit_exposure_rollout%','clearance gate is behind the rollout switch');
SELECT ok(pg_get_functiondef('public.decide_finance_dispatch_clearance_v1(uuid,text,text,text,text,text,uuid)'::regprocedure) LIKE '%v_settlement-''facts_as_of''-''credit_exposure''%','idempotent replay ignores volatile exposure facts');
SELECT ok(pg_get_functiondef('public.decide_finance_dispatch_clearance_v1(uuid,text,text,text,text,text,uuid)'::regprocedure) LIKE '%FINANCE_DISPATCH_CLEARANCE_BALANCE_OUTSTANDING%' AND pg_get_functiondef('public.decide_finance_dispatch_clearance_v1(uuid,text,text,text,text,text,uuid)'::regprocedure) LIKE '%FINANCE_DISPATCH_CLEARANCE_EWAY_REQUIRED%','existing balance and e-way gates are intact');
SELECT ok(pg_get_functiondef('public.decide_finance_dispatch_clearance_v1(uuid,text,text,text,text,text,uuid)'::regprocedure) LIKE '%state=''converted''%','a granted clearance converts the reservation');
SELECT ok(NOT has_function_privilege('anon','public.decide_finance_dispatch_clearance_v1(uuid,text,text,text,text,text,uuid)','EXECUTE'),'clearance not public');
SELECT ok(public.cash_aggregate_eligible_minor_v1(1,0,0,0,true),'earlier guardrails still present');
-- Review findings: durable dispatch evidence, reservation validity, no double charge, upgrade-safe replay, extension control.
SELECT has_column('public','credit_exposure_reservations','expires_at','reservations record the validity of the approval they rest on');
SELECT ok(NOT has_function_privilege('authenticated','public.credit_invoice_counts_as_utilized_v1(uuid)','EXECUTE') AND pg_get_functiondef('public.credit_invoice_counts_as_utilized_v1(uuid)'::regprocedure) LIKE '%dispatch_proof_packets%','physical dispatch evidence keeps exposure counted even if clearance is revoked');
SELECT ok(pg_get_functiondef('public.credit_exposure_company_v1(uuid,timestamptz)'::regprocedure) LIKE '%expires_at%' AND pg_get_functiondef('public.credit_exposure_company_v1(uuid,timestamptz)'::regprocedure) LIKE '%credit_invoice_counts_as_utilized_v1%','expired reservations stop consuming headroom');
SELECT ok(pg_get_functiondef('public.reserve_credit_exposure_v1(uuid,text,text,text)'::regprocedure) LIKE '%CREDIT_RESERVATION_INVOICE_ALREADY_UTILIZED%' AND pg_get_functiondef('public.reserve_credit_exposure_v1(uuid,text,text,text)'::regprocedure) LIKE '%Expired with the credit approval%','no second reservation for a utilized invoice; lapsed reservations are closed first');
SELECT ok(pg_get_functiondef('public.decide_finance_dispatch_clearance_v1(uuid,text,text,text,text,text,uuid)'::regprocedure) LIKE '%Released by dispatch clearance%','a grant that uses no credit releases the obsolete reservation');
SELECT ok(pg_get_functiondef('public.decide_finance_dispatch_clearance_v1(uuid,text,text,text,text,text,uuid)'::regprocedure) LIKE '%variance_moved_from_wallet%' AND pg_get_functiondef('public.decide_finance_dispatch_clearance_v1(uuid,text,text,text,text,text,uuid)'::regprocedure) LIKE '%reversed_receipts%','the replay fingerprint stays compatible with decisions stored before the upgrade');
SELECT ok(pg_get_functiondef('public.set_final_invoice_due_date_v1(uuid,date,text,integer,text,text,text)'::regprocedure) LIKE '%EXTENSION_INDEPENDENT_APPROVER_REQUIRED%','a later due date needs a different approver than the date it replaces');
SELECT has_table('public','final_invoice_credit_term_proposals','version-bound credit term proposals');
SELECT has_table('public','final_invoice_credit_term_approvals','independent sanction approvals');
SELECT has_column('public','final_invoice_due_dates','sanction_id','each due-date version binds its sanction');
SELECT ok(NOT has_function_privilege('authenticated','public.propose_final_invoice_credit_term_v1(uuid,integer,text,text,text)','EXECUTE') AND NOT has_function_privilege('service_role','public.approve_final_invoice_credit_term_v1(uuid,text,text)','EXECUTE'),'term writers stay held');
SELECT ok(pg_get_functiondef('public.approve_final_invoice_credit_term_v1(uuid,text,text)'::regprocedure) LIKE '%assert_credit_actor_v1%' AND pg_get_functiondef('public.approve_final_invoice_credit_term_v1(uuid,text,text)'::regprocedure) LIKE '%CREDIT_TERM_INDEPENDENT_APPROVER_REQUIRED%','sanction needs independent AAL2 approval');
SELECT ok(pg_get_functiondef('public.set_final_invoice_due_date_v1(uuid,date,text,integer,text,text,text)'::regprocedure) LIKE '%FINAL_INVOICE_DUE_DATE_SANCTION_REQUIRED%' AND pg_get_functiondef('public.set_final_invoice_due_date_v1(uuid,date,text,integer,text,text,text)'::regprocedure) LIKE '%v_fi.invoice_date+v_sanction.credit_days%','even initial due date requires exact sanctioned term');
SELECT is(public.credit_coverage_expiry_internal_v1(100,ARRAY[50,50]::numeric[],ARRAY[NULL,'2027-01-01T00:00:00Z'::timestamptz]),'2027-01-01T00:00:00Z'::timestamptz,'mixed approvals expire when needed finite credit expires');
SELECT is(public.credit_coverage_expiry_internal_v1(50,ARRAY[50,50]::numeric[],ARRAY[NULL,'2027-01-01T00:00:00Z'::timestamptz]),NULL::timestamptz,'indefinite credit alone covers the reservation');
SELECT is(public.credit_coverage_expiry_internal_v1(100,ARRAY[50,50,50]::numeric[],ARRAY['2027-01-01T00:00:00Z'::timestamptz,'2027-02-01T00:00:00Z'::timestamptz,'2027-03-01T00:00:00Z'::timestamptz]),'2027-02-01T00:00:00Z'::timestamptz,'only the needed approvals determine expiry');
SELECT throws_ok($$SELECT public.credit_coverage_expiry_internal_v1(101,ARRAY[100]::numeric[],ARRAY[NULL]::timestamptz[])$$,'22023','CREDIT_COVERAGE_EXPIRY_INPUT_INVALID','insufficient approved amounts denied');
SELECT ok(NOT has_function_privilege('authenticated','public.credit_coverage_expiry_internal_v1(bigint,numeric[],timestamptz[])','EXECUTE'),'expiry calculator is internal');
SELECT ok(pg_get_functiondef('public.credit_exposure_company_v1(uuid,timestamptz)'::regprocedure) LIKE '%NOT public.credit_invoice_counts_as_utilized_v1(x.order_id)%','utilized receivable not double counted as reservation');
SELECT ok(pg_get_functiondef('public.credit_invoice_counts_as_utilized_v1(uuid)'::regprocedure) LIKE '%b2b_dispatch_gate_decisions%' AND pg_get_functiondef('public.credit_invoice_counts_as_utilized_v1(uuid)'::regprocedure) LIKE '%g.decision=''released''%','released cartons count even without dispatch proof');
SELECT has_column('public','credit_exposure_reservations','requested_exception_reason','reservation stores exact requested exception reason');
SELECT ok(pg_get_functiondef('public.reserve_credit_exposure_v1(uuid,text,text,text)'::regprocedure) LIKE '%v_prior.evidence_reference IS DISTINCT FROM btrim(p_evidence_reference)%' AND pg_get_functiondef('public.reserve_credit_exposure_v1(uuid,text,text,text)'::regprocedure) LIKE '%v_prior.requested_exception_reason IS DISTINCT FROM v_reason%','reservation replay requires original evidence and exception reason');
SELECT ok(pg_get_functiondef('public.reserve_credit_exposure_v1(uuid,text,text,text)'::regprocedure) LIKE '%''expires_at'',v_prior.expires_at%' AND pg_get_functiondef('public.reserve_credit_exposure_v1(uuid,text,text,text)'::regprocedure) LIKE '%''valid_for_clearance'',v_valid%','replay reports validity independently of stored state');
SELECT ok(NOT has_function_privilege('authenticated','public.assert_gate_financial_funding_v1(uuid,uuid)','EXECUTE') AND NOT has_function_privilege('service_role','public.assert_gate_financial_funding_v1(uuid,uuid)','EXECUTE'),'physical release funding assertion internal');
SELECT ok(pg_get_functiondef('public.assert_gate_financial_funding_v1(uuid,uuid)'::regprocedure) LIKE '%finance_dispatch_cheque_invalidations%' AND pg_get_functiondef('public.assert_gate_financial_funding_v1(uuid,uuid)'::regprocedure) LIKE '%dishonour_hold%' AND pg_get_functiondef('public.assert_gate_financial_funding_v1(uuid,uuid)'::regprocedure) LIKE '%FINANCE_DISPATCH_CURRENT_CREDIT_INSUFFICIENT%','physical release rejects invalidated grants, unresolved cheque holds and expired credit');
SELECT ok(position('lock_finance_dispatch_eligibility_company_v1' in pg_get_functiondef('public.release_b2b_dispatch_carton_at_gate_v1(uuid,uuid)'::regprocedure)) BETWEEN 1 AND position('assert_gate_financial_funding_v1' in pg_get_functiondef('public.release_b2b_dispatch_carton_at_gate_v1(uuid,uuid)'::regprocedure)) AND position('assert_gate_financial_funding_v1' in pg_get_functiondef('public.release_b2b_dispatch_carton_at_gate_v1(uuid,uuid)'::regprocedure)) < position('UPDATE public.b2b_dispatch_cartons' in pg_get_functiondef('public.release_b2b_dispatch_carton_at_gate_v1(uuid,uuid)'::regprocedure)),'current funding checked under eligibility lock before physical handover');
SELECT ok(pg_get_functiondef('public.credit_invoice_counts_as_utilized_v1(uuid)'::regprocedure) LIKE '%finance_dispatch_cheque_invalidations%','unused invalidated grants release headroom; physical release remains counted');
SELECT ok(pg_get_functiondef('public.reserve_credit_exposure_v1(uuid,text,text,text)'::regprocedure) LIKE '%v_valid := (v_exposure->>''sanctioned_limit_minor'')::bigint > 0%' AND pg_get_functiondef('public.reserve_credit_exposure_v1(uuid,text,text,text)'::regprocedure) LIKE '%v_exposure->>''headroom_minor''%','replayed validity checks current company limit and headroom');
SELECT ok(pg_get_functiondef('public.assert_gate_financial_funding_v1(uuid,uuid)'::regprocedure) LIKE '%v_cutoff:=clock_timestamp()%' AND pg_get_functiondef('public.assert_gate_financial_funding_v1(uuid,uuid)'::regprocedure) LIKE '%credit_exposure_for_invoice_v1(v_fi.id,v_cutoff)%','locked gate uses a fresh credit cutoff');
SELECT ok(pg_get_functiondef('public.credit_exposure_for_invoice_v1(uuid,timestamptz)'::regprocedure) LIKE '%cr.expires_at > p_cutoff%' AND pg_get_functiondef('public.credit_exposure_for_invoice_v1(uuid,timestamptz)'::regprocedure) LIKE '%credit_exposure_company_v1(v_fi.company_id, p_cutoff)%' AND pg_get_functiondef('public.credit_exposure_company_v1(uuid,timestamptz)'::regprocedure) LIKE '%cr.expires_at > p_cutoff%','invoice coverage and company headroom share the same cutoff');
SELECT ok(pg_get_functiondef('public.release_b2b_dispatch_carton_at_gate_v1(uuid,uuid)'::regprocedure) LIKE '%v_eway.valid_until<=clock_timestamp()%','eway evidence expiry is checked after the eligibility wait');
-- The actual overlapping-session physical release regression also runs in
-- scripts/test-oa-fin-pay-002-credit-expiry-two-session.sh via the canonical
-- local schema release readiness harness.
-- Same-statement behavioral regression: the outer statement begins with valid
-- company credit, then reaches eligibility evaluation just after expiry.
-- This deterministic pre-lock variant exercises the real reservation RPC.
SELECT lives_ok($expiry$
DO $test$
DECLARE
  v_actor uuid := 'e5000000-0000-4000-8000-000000000001';
  v_company uuid := 'e5000000-0000-4000-8000-000000000010';
  v_order uuid := 'e5000000-0000-4000-8000-000000000020';
  v_version uuid := 'e5000000-0000-4000-8000-000000000050';
  v_pi uuid := 'e5000000-0000-4000-8000-000000000060';
  v_dpl uuid := 'e5000000-0000-4000-8000-000000000070';
  v_invoice uuid := 'e5000000-0000-4000-8000-000000000080';
  v_expires timestamptz;
  v_grant uuid := 'e5000000-0000-4000-8000-000000000090';
BEGIN
  SET LOCAL session_replication_role = replica;
  INSERT INTO auth.users(id,email) VALUES(v_actor,'oa-fin-expiry@test.invalid');
  INSERT INTO public.users(id,role,name,is_active) VALUES(v_actor,'FINANCE_HEAD','Expiry fixture',true);
  INSERT INTO public.companies(id,business_name,status) VALUES(v_company,'OA expiry fixture','active');
  INSERT INTO public.orders(id,company_id,order_number,order_origin,tracking_token,status,sales_order_value,advance_required)
    VALUES(v_order,v_company,'OA-FIN-EXPIRY','MANUAL','oa-fin-expiry','cleared_for_dispatch',118,0);
  INSERT INTO public.final_invoices(id,order_id,company_id,proforma_invoice_id,commercial_version_id,finance_dpl_receipt_id,
    invoice_number,invoice_date,taxable_total,tax_total,gross_total,status,document_reference,invoice_fingerprint,
    issued_by,issued_role,reason,correlation_id,idempotency_key)
  VALUES(v_invoice,v_order,v_company,v_pi,v_version,v_dpl,'OA-FIN-EXPIRY-INV',current_date,100,18,118,'ISSUED','fixture/expiry',
    repeat('a',64),v_actor,'FINANCE_HEAD','expiry fixture','oa-fin-expiry-invoice','oa-fin-expiry-invoice-key');
  v_expires:=clock_timestamp()+interval '200 milliseconds';
  INSERT INTO public.credit_requests(company_id,requested_by,credit_type,requested_amount,status,notes,expires_at)
    VALUES(v_company,v_actor,'long_term_limit',1000,'approved','expiry company limit',v_expires);
  INSERT INTO public.credit_requests(company_id,requested_by,credit_type,requested_amount,status,notes,
    order_id,proforma_invoice_id,commercial_version_id,expires_at)
    VALUES(v_company,v_actor,'short_term_so',118,'approved','invoice approval remains valid',v_order,v_pi,v_version,NULL);
  SET LOCAL session_replication_role = default;
  PERFORM set_config('request.jwt.claims',json_build_object('sub',v_actor::text,'role','authenticated','aal','aal2')::text,true);
  IF (public.credit_exposure_company_v1(v_company,statement_timestamp())->>'sanctioned_limit_minor')::bigint<>100000 THEN
    RAISE EXCEPTION 'expiry fixture lacks valid statement-start credit';
  END IF;
  PERFORM pg_sleep_until(v_expires+interval '10 milliseconds');
  IF clock_timestamp()<=v_expires OR statement_timestamp()>=v_expires THEN
    RAISE EXCEPTION 'expiry fixture did not cross boundary in same statement';
  END IF;
  BEGIN
    PERFORM public.reserve_credit_exposure_v1(v_invoice,'fixture expiry evidence','oa-fin-expiry-reserve-key',NULL);
    RAISE EXCEPTION 'expired company credit was accepted';
  EXCEPTION WHEN SQLSTATE '55000' THEN
    IF SQLERRM<>'CREDIT_NOT_SANCTIONED' THEN RAISE; END IF;
  END;
  IF EXISTS(SELECT 1 FROM public.credit_exposure_reservations WHERE final_invoice_id=v_invoice) THEN
    RAISE EXCEPTION 'expired credit wrote a reservation';
  END IF;
  -- Enable only inside this rolled-back pgTAP fixture, then exercise the
  -- physical gate's real funding assertion with both eligibility locks held.
  SET LOCAL session_replication_role = replica;
  INSERT INTO public.finance_clearance_events(id,order_id,company_id,proforma_invoice_id,commercial_version_id,clearance_type,decision,
    commercial_value,required_advance,verified_payment_amount,wallet_applied_amount,approved_credit_amount,covered_amount,reason,evidence_reference,
    actor_id,actor_role,source_channel,source_reference,correlation_id,idempotency_key,facts_snapshot,created_at)
  VALUES(v_grant,v_order,v_company,v_pi,v_version,'DISPATCH','GRANTED',118,0,0,0,118,118,'fixture','fixture',
    v_actor,'FINANCE_HEAD','FINANCE',v_invoice::text,'oa-fin-expiry-grant','oa-fin-expiry-grant-key','{}',statement_timestamp());
  SET LOCAL session_replication_role = default;
  UPDATE public.finance_credit_exposure_rollout SET enabled=true WHERE singleton;
  PERFORM public.lock_finance_dispatch_eligibility_v1(v_order);
  PERFORM public.lock_finance_dispatch_eligibility_company_v1(v_company);
  BEGIN
    PERFORM public.assert_gate_financial_funding_v1(v_order,v_grant);
    RAISE EXCEPTION 'expired credit passed locked gate assertion';
  EXCEPTION WHEN SQLSTATE '55000' THEN
    IF SQLERRM<>'FINANCE_DISPATCH_CURRENT_CREDIT_INSUFFICIENT' THEN RAISE; END IF;
  END;
  UPDATE public.finance_credit_exposure_rollout SET enabled=false WHERE singleton;
END;
$test$;
$expiry$,'reservation and locked gate funding reject expired company approval despite valid statement-start facts');
SELECT * FROM finish();
ROLLBACK;
