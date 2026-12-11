-- Contract for migration 20261211150000_oa_fin_pay_002_credit_exposure_dispatch_clearance.sql.
-- Due dates, atomic credit exposure reservation, dispatch clearance gate and the repayment review separation.
-- Structure, privileges and definitions only: the invoice and clearance tables need full commercial fixtures.
BEGIN;
SELECT plan(52);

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
SELECT ok(pg_get_functiondef('public.credit_exposure_for_invoice_v1(uuid)'::regprocedure) LIKE '%''credit_is_repayment'', false%','exposure facts state that credit is not repayment');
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
SELECT ok(pg_get_functiondef('public.credit_exposure_company_v1(uuid)'::regprocedure) LIKE '%expires_at%' AND pg_get_functiondef('public.credit_exposure_company_v1(uuid)'::regprocedure) LIKE '%credit_invoice_counts_as_utilized_v1%','expired reservations stop consuming headroom');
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
SELECT ok(pg_get_functiondef('public.credit_exposure_company_v1(uuid)'::regprocedure) LIKE '%NOT public.credit_invoice_counts_as_utilized_v1(x.order_id)%','utilized receivable not double counted as reservation');
SELECT * FROM finish();
ROLLBACK;
