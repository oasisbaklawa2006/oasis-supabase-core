-- Contract for migration 20261211090000_oa_fin_pay_002_verified_beneficiary_authority.sql.
-- Verified beneficiary registry and wallet withdrawal hardening. Disposable, rolled-back fixtures only; no provider calls.
BEGIN;
SELECT plan(36);

-- Structure and privileges.
SELECT has_table('public','company_verified_beneficiaries','beneficiary registry');
SELECT has_table('public','company_beneficiary_events','beneficiary audit table');
SELECT ok(NOT has_table_privilege('authenticated','public.company_verified_beneficiaries','INSERT'),'no direct beneficiary insert');
SELECT ok(NOT has_table_privilege('authenticated','public.company_verified_beneficiaries','UPDATE'),'no direct beneficiary state change');
SELECT ok(NOT has_table_privilege('service_role','public.company_verified_beneficiaries','UPDATE'),'no service-role beneficiary shortcut');
SELECT ok(NOT has_table_privilege('authenticated','public.company_beneficiary_events','INSERT'),'no direct audit writes');
SELECT ok(NOT has_function_privilege('authenticated','public.submit_company_beneficiary_v1(text,text,text,text,text,text)','EXECUTE'),'submission held pending activation review');
SELECT ok(NOT has_function_privilege('authenticated','public.decide_company_beneficiary_v1(uuid,text,text,text,text)','EXECUTE'),'verification held pending activation review');
SELECT ok(NOT has_function_privilege('service_role','public.decide_company_beneficiary_v1(uuid,text,text,text,text)','EXECUTE'),'no service-role verification shortcut');
SELECT ok(has_function_privilege('authenticated','public.list_company_beneficiaries_finance_v1(uuid)','EXECUTE'),'Finance read granted subject to actor authorization');
SELECT ok(NOT has_function_privilege('anon','public.list_company_beneficiaries_finance_v1(uuid)','EXECUTE'),'beneficiary list not public');

-- Withdrawals reference a beneficiary; the free-text signature is gone and stays held.
SELECT hasnt_function('public','request_wallet_withdrawal_v1',ARRAY['bigint','text','text'],'free-text destination signature removed');
SELECT has_function('public','request_wallet_withdrawal_v1',ARRAY['bigint','uuid','text'],'beneficiary-bound request signature');
SELECT ok(NOT has_function_privilege('authenticated','public.request_wallet_withdrawal_v1(bigint,uuid,text)','EXECUTE'),'request still held pending activation review');
SELECT ok(NOT has_function_privilege('authenticated','public.decide_wallet_withdrawal_v1(uuid,text,text,text,text,text)','EXECUTE'),'payout decision still held');
SELECT ok(pg_get_functiondef('public.request_wallet_withdrawal_v1(bigint,uuid,text)'::regprocedure) LIKE '%WALLET_WITHDRAWAL_BENEFICIARY_NOT_VERIFIED%' AND pg_get_functiondef('public.request_wallet_withdrawal_v1(bigint,uuid,text)'::regprocedure) LIKE '%FOR SHARE%','request requires a locked verified same-company beneficiary');
SELECT ok(pg_get_functiondef('public.decide_wallet_withdrawal_v1(uuid,text,text,text,text,text)'::regprocedure) LIKE '%v_beneficiary_state <> ''verified''%','reserve and payout authorization re-verify the beneficiary');
SELECT ok(pg_get_functiondef('public.decide_wallet_withdrawal_v1(uuid,text,text,text,text,text)'::regprocedure) LIKE '%assert_credit_actor_v1%','payout decisions keep the Finance actor check');
SELECT ok(pg_get_functiondef('public.assert_credit_actor_v1(uuid,text)'::regprocedure) LIKE '%has_step_up_auth%','the actor check enforces AAL2 step-up');
SELECT ok(pg_get_functiondef('public.decide_company_beneficiary_v1(uuid,text,text,text,text)'::regprocedure) LIKE '%COMPANY_BENEFICIARY_SELF_VERIFICATION_DENIED%' AND pg_get_functiondef('public.decide_company_beneficiary_v1(uuid,text,text,text,text)'::regprocedure) LIKE '%assert_credit_actor_v1%','verification is independent and step-up gated');
SELECT ok(pg_get_functiondef('public.decide_company_beneficiary_v1(uuid,text,text,text,text)'::regprocedure) LIKE '%COMPANY_BENEFICIARY_IN_USE%','a beneficiary with an open withdrawal cannot be revoked');

-- Fixtures: two staff, one company.
INSERT INTO auth.users (id, email) VALUES
  ('e1000000-0000-4000-8000-000000000001','oa-fin-beneficiary-submitter@example.invalid'),
  ('e1000000-0000-4000-8000-000000000002','oa-fin-beneficiary-verifier@example.invalid');
INSERT INTO public.companies(id,business_name,status) VALUES ('e1000000-0000-4000-8000-0000000000c1','OA FIN PAY 002 beneficiary fixture','active');
INSERT INTO public.company_verified_beneficiaries(id,company_id,account_holder_name,bank_name,ifsc,account_last4,account_fingerprint,proof_reference,request_key,submitted_by)
VALUES ('e1000000-0000-4000-8000-0000000000b1','e1000000-0000-4000-8000-0000000000c1','Fixture Holder','Fixture Bank','FIXB0000001','1234',repeat('a',64),'private/proof-1','fixture-request-key-0001','e1000000-0000-4000-8000-000000000001');

SELECT is((SELECT state FROM public.company_verified_beneficiaries WHERE id='e1000000-0000-4000-8000-0000000000b1'),'pending','new beneficiaries start pending, never verified');
SELECT throws_ok($$INSERT INTO public.company_verified_beneficiaries(company_id,account_holder_name,bank_name,ifsc,account_last4,account_fingerprint,proof_reference,request_key,submitted_by,state,decided_by,decided_at,decision_reason,decision_evidence_reference) VALUES ('e1000000-0000-4000-8000-0000000000c1','Self','Fixture Bank','FIXB0000001','9999',repeat('b',64),'private/proof-2','fixture-request-key-0002','e1000000-0000-4000-8000-000000000001','verified','e1000000-0000-4000-8000-000000000001',now(),'self','self')$$,'23514',NULL,'a submitter cannot be the decider');
SELECT throws_ok($$INSERT INTO public.company_verified_beneficiaries(company_id,account_holder_name,bank_name,ifsc,account_last4,account_fingerprint,proof_reference,request_key,submitted_by) VALUES ('e1000000-0000-4000-8000-0000000000c1','Dup','Fixture Bank','FIXB0000001','1234',repeat('a',64),'private/proof-3','fixture-request-key-0003','e1000000-0000-4000-8000-000000000001')$$,'23505',NULL,'a live account registers once per company');
SELECT throws_ok($$INSERT INTO public.company_verified_beneficiaries(company_id,account_holder_name,bank_name,ifsc,account_last4,account_fingerprint,proof_reference,request_key,submitted_by) VALUES ('e1000000-0000-4000-8000-0000000000c1','Bad','Fixture Bank','not-an-ifsc','1234',repeat('c',64),'private/proof-4','fixture-request-key-0004','e1000000-0000-4000-8000-000000000001')$$,'23514',NULL,'malformed IFSC refused');
SELECT throws_ok($$UPDATE public.company_verified_beneficiaries SET account_holder_name='Changed' WHERE id='e1000000-0000-4000-8000-0000000000b1'$$,'55000','COMPANY_BENEFICIARY_IDENTITY_IMMUTABLE','identity facts are immutable');
SELECT throws_ok($$UPDATE public.company_verified_beneficiaries SET state='revoked',decided_by='e1000000-0000-4000-8000-000000000002',decided_at=now(),decision_reason='r',decision_evidence_reference='e' WHERE id='e1000000-0000-4000-8000-0000000000b1'$$,'55000','COMPANY_BENEFICIARY_TRANSITION_DENIED','pending cannot jump to revoked');
SELECT lives_ok($$UPDATE public.company_verified_beneficiaries SET state='verified',decided_by='e1000000-0000-4000-8000-000000000002',decided_at=now(),decision_reason='proof checked',decision_evidence_reference='private/verification-1' WHERE id='e1000000-0000-4000-8000-0000000000b1'$$,'pending to verified by an independent decider');
SELECT throws_ok($$UPDATE public.company_verified_beneficiaries SET state='pending',decided_by=NULL,decided_at=NULL,decision_reason=NULL,decision_evidence_reference=NULL WHERE id='e1000000-0000-4000-8000-0000000000b1'$$,'55000','COMPANY_BENEFICIARY_TRANSITION_DENIED','verified cannot return to pending');
SELECT throws_ok($$DELETE FROM public.company_verified_beneficiaries WHERE id='e1000000-0000-4000-8000-0000000000b1'$$,'55000','COMPANY_BENEFICIARY_DELETE_DENIED','beneficiaries are never deleted');
SELECT lives_ok($$UPDATE public.company_verified_beneficiaries SET state='revoked',decided_by='e1000000-0000-4000-8000-000000000002',decided_at=now(),decision_reason='closed account',decision_evidence_reference='private/revoke-1' WHERE id='e1000000-0000-4000-8000-0000000000b1'$$,'verified to revoked');
SELECT lives_ok($$INSERT INTO public.company_verified_beneficiaries(company_id,account_holder_name,bank_name,ifsc,account_last4,account_fingerprint,proof_reference,request_key,submitted_by) VALUES ('e1000000-0000-4000-8000-0000000000c1','Fixture Holder','Fixture Bank','FIXB0000001','1234',repeat('a',64),'private/proof-5','fixture-request-key-0005','e1000000-0000-4000-8000-000000000001')$$,'a revoked account may be resubmitted');

-- Audit trail is append-only.
INSERT INTO public.company_beneficiary_events(beneficiary_id,event_key,action,state_after,actor_id,reason,evidence_reference)
VALUES ('e1000000-0000-4000-8000-0000000000b1','fixture-event-key-0001','submit','pending','e1000000-0000-4000-8000-000000000001','submitted','private/proof-1');
SELECT throws_ok($$UPDATE public.company_beneficiary_events SET reason='rewritten' WHERE beneficiary_id='e1000000-0000-4000-8000-0000000000b1'$$,'55000',NULL,'audit events cannot be rewritten');

-- A withdrawal without a beneficiary is refused at the table, whatever path wrote it.
SELECT throws_ok($$INSERT INTO public.wallet_withdrawal_requests(company_id,amount_minor,requested_by,destination_reference,request_key) VALUES ('e1000000-0000-4000-8000-0000000000c1',100,'e1000000-0000-4000-8000-000000000001','free text','fixture-request-key-0006')$$,'23514',NULL,'withdrawals require a beneficiary');
-- Review findings: an audited cancellation of a reserved withdrawal, and the exact beneficiary on the Finance read.
SELECT ok(pg_get_functiondef('public.decide_wallet_withdrawal_v1(uuid,text,text,text,text,text)'::regprocedure) LIKE '%withdrawal-cancel:%' AND pg_get_functiondef('public.decide_wallet_withdrawal_v1(uuid,text,text,text,text,text)'::regprocedure) LIKE '%''cancelled''%','a reserved withdrawal can be cancelled before payout, releasing the reservation once');
SELECT ok(has_function_privilege('authenticated','public.list_wallet_withdrawals_finance_v2(uuid)','EXECUTE') AND NOT has_function_privilege('anon','public.list_wallet_withdrawals_finance_v2(uuid)','EXECUTE') AND pg_get_function_result('public.list_wallet_withdrawals_finance_v2(uuid)'::regprocedure) LIKE '%beneficiary_id%','the Finance withdrawal read returns the exact beneficiary');
SELECT * FROM finish();
ROLLBACK;
