-- Contract for migration 20261211220000_wa05_wa01_governed_read_projections.sql.
-- WA-05/WA-01: read-only scope, privilege and behavioral contracts. Disposable replay only.
BEGIN;
SELECT plan(39);
SELECT ok(has_function_privilege('authenticated','public.list_final_invoice_credit_terms_v1(uuid,uuid,uuid,uuid,integer)','EXECUTE') AND NOT has_function_privilege('anon','public.list_final_invoice_credit_terms_v1(uuid,uuid,uuid,uuid,integer)','EXECUTE') AND NOT has_function_privilege('service_role','public.list_final_invoice_credit_terms_v1(uuid,uuid,uuid,uuid,integer)','EXECUTE'), 'public.list_final_invoice_credit_terms_v1(uuid,uuid,uuid,uuid,integer): only authenticated execution');
SELECT ok((SELECT prosecdef AND provolatile='s' AND proconfig IS NOT NULL FROM pg_proc WHERE oid='public.list_final_invoice_credit_terms_v1(uuid,uuid,uuid,uuid,integer)'::regprocedure), 'public.list_final_invoice_credit_terms_v1(uuid,uuid,uuid,uuid,integer): stable guarded definer');
SELECT ok(has_function_privilege('authenticated','public.list_my_ops_triage_items_v1(uuid,integer)','EXECUTE') AND NOT has_function_privilege('anon','public.list_my_ops_triage_items_v1(uuid,integer)','EXECUTE') AND NOT has_function_privilege('service_role','public.list_my_ops_triage_items_v1(uuid,integer)','EXECUTE'), 'public.list_my_ops_triage_items_v1(uuid,integer): only authenticated execution');
SELECT ok((SELECT prosecdef AND provolatile='s' AND proconfig IS NOT NULL FROM pg_proc WHERE oid='public.list_my_ops_triage_items_v1(uuid,integer)'::regprocedure), 'public.list_my_ops_triage_items_v1(uuid,integer): stable guarded definer');
SELECT ok((SELECT relrowsecurity FROM pg_class WHERE oid='public.final_invoice_credit_term_proposals'::regclass) AND NOT has_table_privilege('authenticated','public.final_invoice_credit_term_proposals','SELECT,INSERT,UPDATE,DELETE') AND NOT has_table_privilege('anon','public.final_invoice_credit_term_proposals','SELECT,INSERT,UPDATE,DELETE'), 'final_invoice_credit_term_proposals: RLS and no direct client access');
SELECT ok((SELECT relrowsecurity FROM pg_class WHERE oid='public.final_invoice_credit_term_approvals'::regclass) AND NOT has_table_privilege('authenticated','public.final_invoice_credit_term_approvals','SELECT,INSERT,UPDATE,DELETE') AND NOT has_table_privilege('anon','public.final_invoice_credit_term_approvals','SELECT,INSERT,UPDATE,DELETE'), 'final_invoice_credit_term_approvals: RLS and no direct client access');
SELECT ok((SELECT relrowsecurity FROM pg_class WHERE oid='public.ops_triage_items'::regclass) AND NOT has_table_privilege('authenticated','public.ops_triage_items','SELECT,INSERT,UPDATE,DELETE') AND NOT has_table_privilege('anon','public.ops_triage_items','SELECT,INSERT,UPDATE,DELETE'), 'ops_triage_items: RLS and no direct client access');
SELECT ok((SELECT relrowsecurity FROM pg_class WHERE oid='public.ops_triage_snoozes'::regclass) AND NOT has_table_privilege('authenticated','public.ops_triage_snoozes','SELECT,INSERT,UPDATE,DELETE') AND NOT has_table_privilege('anon','public.ops_triage_snoozes','SELECT,INSERT,UPDATE,DELETE'), 'ops_triage_snoozes: RLS and no direct client access');
SELECT ok(NOT has_function_privilege('authenticated','public.propose_final_invoice_credit_term_v1(uuid,integer,text,text,text)','EXECUTE') AND NOT has_function_privilege('service_role','public.propose_final_invoice_credit_term_v1(uuid,integer,text,text,text)','EXECUTE'), 'public.propose_final_invoice_credit_term_v1(uuid,integer,text,text,text): mutation held');
SELECT ok(NOT has_function_privilege('authenticated','public.approve_final_invoice_credit_term_v1(uuid,text,text)','EXECUTE') AND NOT has_function_privilege('service_role','public.approve_final_invoice_credit_term_v1(uuid,text,text)','EXECUTE'), 'public.approve_final_invoice_credit_term_v1(uuid,text,text): mutation held');
SELECT ok(NOT has_function_privilege('authenticated','public.reconcile_dishonour_hold_v1(uuid,text,bigint,date,text,text,text)','EXECUTE') AND NOT has_function_privilege('service_role','public.reconcile_dishonour_hold_v1(uuid,text,bigint,date,text,text,text)','EXECUTE'), 'public.reconcile_dishonour_hold_v1(uuid,text,bigint,date,text,text,text): mutation held');
SELECT ok(NOT (SELECT enabled FROM public.finance_credit_exposure_rollout WHERE singleton), 'credit rollout stays disabled');

-- Disposable fixture only. Replica mode mirrors existing finance contract tests; no production access.
SET LOCAL session_replication_role = replica;
INSERT INTO auth.users(id,email) VALUES ('fa050000-0000-4000-8000-000000000001','wa05-maker@test.invalid'),('fa050000-0000-4000-8000-000000000002','wa05-checker@test.invalid'),('fa050000-0000-4000-8000-000000000003','wa05-exec@test.invalid'),('fa050000-0000-4000-8000-000000000004','wa05-inactive@test.invalid');
INSERT INTO public.users(id,role,name,is_active) VALUES ('fa050000-0000-4000-8000-000000000001','FINANCE_HEAD','WA05 maker',true),('fa050000-0000-4000-8000-000000000002','ADMIN','WA05 checker',true),('fa050000-0000-4000-8000-000000000003','FINANCE_EXEC','WA05 executive',true),('fa050000-0000-4000-8000-000000000004','FINANCE_HEAD','WA05 inactive',false);
INSERT INTO public.companies(id,business_name,status) VALUES ('fa050000-0000-4000-8000-000000000010','WA05 Company One','active'),('fa050000-0000-4000-8000-000000000011','WA05 Company Two','active');
INSERT INTO public.final_invoices(id,order_id,company_id,proforma_invoice_id,commercial_version_id,finance_dpl_receipt_id,
 invoice_number,invoice_date,taxable_total,tax_total,gross_total,status,document_reference,invoice_fingerprint,issued_by,issued_role,reason,correlation_id,idempotency_key)
VALUES
 ('fa050000-0000-4000-8000-000000000020','fa050000-0000-4000-8000-000000000020','fa050000-0000-4000-8000-000000000010','fa050000-0000-4000-8000-000000000020','fa050000-0000-4000-8000-000000000030','fa050000-0000-4000-8000-000000000020','WA05-INV-1',current_date,100,18,118,'ISSUED','fixture/wa05-1',repeat('a',64),'fa050000-0000-4000-8000-000000000001','FINANCE_HEAD','fixture','wa05-invoice-1','wa05-invoice-key-1'),
 ('fa050000-0000-4000-8000-000000000021','fa050000-0000-4000-8000-000000000021','fa050000-0000-4000-8000-000000000011','fa050000-0000-4000-8000-000000000021','fa050000-0000-4000-8000-000000000030','fa050000-0000-4000-8000-000000000021','WA05-INV-2',current_date,100,18,118,'ISSUED','fixture/wa05-2',repeat('b',64),'fa050000-0000-4000-8000-000000000001','FINANCE_HEAD','fixture','wa05-invoice-2','wa05-invoice-key-2'),
 ('fa050000-0000-4000-8000-000000000022','fa050000-0000-4000-8000-000000000022','fa050000-0000-4000-8000-000000000010','fa050000-0000-4000-8000-000000000022','fa050000-0000-4000-8000-000000000031','fa050000-0000-4000-8000-000000000022','WA05-INV-3',current_date,100,18,118,'VOIDED_BY_COMPENSATING_DOCUMENT','fixture/wa05-3',repeat('c',64),'fa050000-0000-4000-8000-000000000001','FINANCE_HEAD','fixture','wa05-invoice-3','wa05-invoice-key-3');
INSERT INTO public.final_invoice_credit_term_proposals(id,final_invoice_id,company_id,commercial_version_id,version,credit_days,reason,evidence_reference,proposed_by,request_key)
VALUES
 ('fa050000-0000-4000-8000-000000000040','fa050000-0000-4000-8000-000000000020','fa050000-0000-4000-8000-000000000010','fa050000-0000-4000-8000-000000000030',1,30,'first proposal','maker evidence 1','fa050000-0000-4000-8000-000000000001','wa05-proposal-key-001'),
 ('fa050000-0000-4000-8000-000000000041','fa050000-0000-4000-8000-000000000020','fa050000-0000-4000-8000-000000000010','fa050000-0000-4000-8000-000000000030',2,45,'second proposal','maker evidence 2','fa050000-0000-4000-8000-000000000001','wa05-proposal-key-002'),
 ('fa050000-0000-4000-8000-000000000042','fa050000-0000-4000-8000-000000000021','fa050000-0000-4000-8000-000000000011','fa050000-0000-4000-8000-000000000030',1,60,'other company','maker evidence 3','fa050000-0000-4000-8000-000000000001','wa05-proposal-key-003'),
 ('fa050000-0000-4000-8000-000000000043','fa050000-0000-4000-8000-000000000022','fa050000-0000-4000-8000-000000000010','fa050000-0000-4000-8000-000000000030',1,15,'stale binding','maker evidence 4','fa050000-0000-4000-8000-000000000001','wa05-proposal-key-004');
INSERT INTO public.final_invoice_credit_term_approvals(proposal_id,approved_by,reason,evidence_reference)
VALUES ('fa050000-0000-4000-8000-000000000040','fa050000-0000-4000-8000-000000000002','checked','checker evidence');
INSERT INTO public.ops_triage_items(id,source_key,owner_id,hard_stop,resolved_at) VALUES
 ('fa050000-0000-4000-8000-000000000050','wa01-fixture-open','fa050000-0000-4000-8000-000000000001',false,NULL),
 ('fa050000-0000-4000-8000-000000000051','wa01-fixture-hard-stop','fa050000-0000-4000-8000-000000000001',true,NULL),
 ('fa050000-0000-4000-8000-000000000052','wa01-fixture-resolved','fa050000-0000-4000-8000-000000000001',false,now()),
 ('fa050000-0000-4000-8000-000000000053','wa01-fixture-other-owner','fa050000-0000-4000-8000-000000000002',false,NULL);
INSERT INTO auth.users(id,email) VALUES ('fa050000-0000-4000-8000-000000000006','wa05-dispatch@test.invalid');
INSERT INTO public.users(id,role,name,is_active) VALUES ('fa050000-0000-4000-8000-000000000006','DISPATCH_MANAGER','WA05 non-finance',true);
SET LOCAL session_replication_role = default;
RESET ROLE;
SELECT set_config('request.jwt.claims', json_build_object('sub', 'fa050000-0000-4000-8000-000000000001', 'role', 'authenticated', 'aal', 'aal2')::text, true);
SET LOCAL ROLE authenticated;

SELECT is((SELECT count(*) FROM public.list_final_invoice_credit_terms_v1('fa050000-0000-4000-8000-000000000010')), 3::bigint, 'company scope returns only own selected company proposals');
SELECT is((SELECT count(*) FROM public.list_final_invoice_credit_terms_v1('fa050000-0000-4000-8000-000000000010','fa050000-0000-4000-8000-000000000021','fa050000-0000-4000-8000-000000000042')), 0::bigint, 'other company proposal and invoice cannot leak through exact filters');
SELECT is((SELECT count(*) FROM public.list_final_invoice_credit_terms_v1('fa050000-0000-4000-8000-000000000010','fa050000-0000-4000-8000-000000000020','fa050000-0000-4000-8000-000000000041')), 1::bigint, 'exact proposal readback');
SELECT is((SELECT invoice_number FROM public.list_final_invoice_credit_terms_v1('fa050000-0000-4000-8000-000000000010','fa050000-0000-4000-8000-000000000020','fa050000-0000-4000-8000-000000000041')), 'WA05-INV-1'::text, 'canonical invoice reference');
SELECT ok((SELECT proposed_by='fa050000-0000-4000-8000-000000000001'::uuid AND version=2 AND credit_days=45 AND approved_by IS NULL AND approval_state='pending' AND is_current FROM public.list_final_invoice_credit_terms_v1('fa050000-0000-4000-8000-000000000010','fa050000-0000-4000-8000-000000000020','fa050000-0000-4000-8000-000000000041')), 'latest pending maker/version is accurate');
SELECT ok((SELECT approved_by='fa050000-0000-4000-8000-000000000002'::uuid AND approved_at IS NOT NULL AND approval_state='approved' AND NOT is_current FROM public.list_final_invoice_credit_terms_v1('fa050000-0000-4000-8000-000000000010','fa050000-0000-4000-8000-000000000020','fa050000-0000-4000-8000-000000000040')), 'approved history remains visible but is not current');
SELECT ok((SELECT NOT is_current FROM public.list_final_invoice_credit_terms_v1('fa050000-0000-4000-8000-000000000010','fa050000-0000-4000-8000-000000000022','fa050000-0000-4000-8000-000000000043')), 'voided or mismatched commercial invoice is not current');
SELECT is((SELECT count(*) FROM public.list_final_invoice_credit_terms_v1('fa050000-0000-4000-8000-000000000010',NULL,NULL,'fa050000-0000-4000-8000-000000000040',1)), 1::bigint, 'bounded keyset page');
SELECT is((SELECT proposal_id FROM public.list_final_invoice_credit_terms_v1('fa050000-0000-4000-8000-000000000010',NULL,NULL,'fa050000-0000-4000-8000-000000000040',1)), 'fa050000-0000-4000-8000-000000000041'::uuid, 'deterministic continuation');
SELECT throws_ok('SELECT * FROM public.list_final_invoice_credit_terms_v1(NULL)', '22023', 'CREDIT_TERM_READ_SCOPE_INVALID', 'missing company rejected');
SELECT throws_ok('SELECT * FROM public.list_final_invoice_credit_terms_v1(''fa050000-0000-4000-8000-000000000010'',NULL,NULL,NULL,101)', '22023', 'CREDIT_TERM_READ_SCOPE_INVALID', 'oversized page rejected');
SELECT is((SELECT count(*) FROM public.list_my_ops_triage_items_v1()), 2::bigint, 'own unresolved triage only');
SELECT ok((SELECT hard_stop FROM public.list_my_ops_triage_items_v1() WHERE item_id='fa050000-0000-4000-8000-000000000051'), 'hard stop remains visible');
SELECT is((SELECT item_id FROM public.list_my_ops_triage_items_v1('fa050000-0000-4000-8000-000000000050',1)), 'fa050000-0000-4000-8000-000000000051'::uuid, 'triage cursor retains real identity');
SELECT throws_ok('SELECT * FROM public.list_my_ops_triage_items_v1(NULL,0)', '22023', 'TRIAGE_READ_LIMIT_INVALID', 'invalid triage page rejected');

RESET ROLE;
SELECT set_config('request.jwt.claims', json_build_object('sub', 'fa050000-0000-4000-8000-000000000002', 'role', 'authenticated', 'aal', 'aal2')::text, true);
SET LOCAL ROLE authenticated;

SELECT is((SELECT count(*) FROM public.list_my_ops_triage_items_v1()), 1::bigint, 'admin cannot read another owner''s triage');
SELECT ok((SELECT approved_by='fa050000-0000-4000-8000-000000000002'::uuid FROM public.list_final_invoice_credit_terms_v1('fa050000-0000-4000-8000-000000000010','fa050000-0000-4000-8000-000000000020','fa050000-0000-4000-8000-000000000040')), 'checker can read own approval');

RESET ROLE;
SELECT set_config('request.jwt.claims', json_build_object('sub', 'fa050000-0000-4000-8000-000000000003', 'role', 'authenticated', 'aal', 'aal2')::text, true);
SET LOCAL ROLE authenticated;

SELECT is((SELECT count(*) FROM public.list_final_invoice_credit_terms_v1('fa050000-0000-4000-8000-000000000010')), 3::bigint, 'Finance executive read authority preserved');

RESET ROLE;
SELECT set_config('request.jwt.claims', json_build_object('sub', 'fa050000-0000-4000-8000-000000000001', 'role', 'authenticated', 'aal', 'aal1')::text, true);
SET LOCAL ROLE authenticated;

SELECT throws_ok('SELECT * FROM public.list_final_invoice_credit_terms_v1(''fa050000-0000-4000-8000-000000000010'')', '42501', 'CREDIT_AAL2_REQUIRED', 'AAL1 cannot read sensitive credit terms');

RESET ROLE;
SELECT set_config('request.jwt.claims', json_build_object('sub', 'fa050000-0000-4000-8000-000000000004', 'role', 'authenticated', 'aal', 'aal2')::text, true);
SET LOCAL ROLE authenticated;

SELECT throws_ok('SELECT * FROM public.list_final_invoice_credit_terms_v1(''fa050000-0000-4000-8000-000000000010'')', '42501', 'CREDIT_TERM_READ_FORBIDDEN', 'inactive Finance staff denied');
SELECT throws_ok('SELECT * FROM public.list_my_ops_triage_items_v1()', '42501', 'TRIAGE_FORBIDDEN', 'inactive triage owner denied');

RESET ROLE;
SELECT set_config('request.jwt.claims', json_build_object('sub', 'fa050000-0000-4000-8000-000000000005', 'role', 'authenticated', 'aal', 'aal2')::text, true);
SET LOCAL ROLE authenticated;

SELECT throws_ok('SELECT * FROM public.list_final_invoice_credit_terms_v1(''fa050000-0000-4000-8000-000000000010'')', '42501', 'CREDIT_TERM_READ_FORBIDDEN', 'unknown actor cannot read Finance');
SELECT throws_ok('SELECT * FROM public.list_my_ops_triage_items_v1()', '42501', 'TRIAGE_FORBIDDEN', 'unknown actor cannot read triage');

RESET ROLE;
SELECT set_config('request.jwt.claims','{}',true);
SET LOCAL ROLE authenticated;

SELECT throws_ok('SELECT * FROM public.list_final_invoice_credit_terms_v1(''fa050000-0000-4000-8000-000000000010'')', '42501', 'CREDIT_TERM_READ_FORBIDDEN', 'missing JWT subject denied');
SELECT throws_ok('SELECT * FROM public.list_my_ops_triage_items_v1()', '42501', 'TRIAGE_FORBIDDEN', 'missing triage actor denied');

RESET ROLE;
SELECT set_config('request.jwt.claims', json_build_object('sub', 'fa050000-0000-4000-8000-000000000006', 'role', 'authenticated', 'aal', 'aal2')::text, true);
SET LOCAL ROLE authenticated;
SELECT throws_ok('SELECT * FROM public.list_final_invoice_credit_terms_v1(''fa050000-0000-4000-8000-000000000010'')','42501',NULL,'active non-Finance staff cannot read sensitive credit terms');
SELECT is((SELECT count(*) FROM public.list_my_ops_triage_items_v1()),0::bigint,'active non-Finance staff may read only their own empty triage queue');
RESET ROLE;
SELECT * FROM finish();
ROLLBACK;
