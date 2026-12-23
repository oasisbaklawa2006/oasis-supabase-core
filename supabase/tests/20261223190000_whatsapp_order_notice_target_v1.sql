-- Contract for 20261223190000_whatsapp_order_notice_target_v1.sql.
begin;
select plan(31);

select ok(has_function_privilege('service_role', 'public.whatsapp_order_notice_target_v1(uuid,text)', 'EXECUTE'), 'service role may ask');
select ok(not has_function_privilege('authenticated', 'public.whatsapp_order_notice_target_v1(uuid,text)', 'EXECUTE'), 'signed-in users may not');
select ok(not has_function_privilege('anon', 'public.whatsapp_order_notice_target_v1(uuid,text)', 'EXECUTE'), 'anonymous users may not');

-- Fixtures only describe facts this function reads; other tables' triggers and
-- foreign keys are covered by their own contracts. Everything rolls back.
set local session_replication_role = replica;

insert into public.companies(id, business_name, status, is_frozen, phone) values
  ('d1900000-0000-4000-8000-000000000001', 'Notice Sweets', 'active', false, '9819000099'),
  ('d1900000-0000-4000-8000-000000000002', 'Other Sweets', 'active', false, '9819000098');
insert into public.whatsapp_contacts(id, phone_number) values
  ('d1900000-0000-4000-8000-000000000011', '919819000011'),
  ('d1900000-0000-4000-8000-000000000012', '919819000012');
insert into public.whatsapp_message_packets(id, contact_id, stitched_content, first_message_at, last_message_at)
select ('d1900000-0000-4000-8000-0000000002' || n)::uuid, ('d1900000-0000-4000-8000-0000000000' || n)::uuid, '{}', now(), now()
from generate_series(11, 12) n;
insert into public.orders(id, company_id, status, order_number, order_origin, tracking_token)
select ('d1900000-0000-4000-8000-0000000000' || n)::uuid, 'd1900000-0000-4000-8000-000000000001',
  s, 'NOTICE-' || n, 'MANUAL', 'notice_fixture_token_' || n
from (values (21, 'submitted'), (22, 'in_production'), (23, 'dispatched'), (24, 'dispatched'), (25, 'dispatched')) v(n, s);
insert into public.dispatch_proof_packets(
  order_id, final_invoice_id, finance_dpl_receipt_id, finance_dispatch_clearance_event_id, transport_snapshot,
  gate_decision_ids, evidence_references, dispatched_at, proof_fingerprint, recorded_by, recorded_role,
  correlation_id, idempotency_key
)
select ('d1900000-0000-4000-8000-0000000000' || n)::uuid, gen_random_uuid(), gen_random_uuid(), gen_random_uuid(), '{}',
  '["gate"]', '["photo"]', now(), repeat('a', 64), gen_random_uuid(), 'ADMIN', 'notice-' || n, 'notice-' || n
from (values (24), (25)) v(n);
insert into public.delivery_proofs(
  order_id, dispatch_proof_id, delivered_at, recipient_reference, evidence_references,
  proof_fingerprint, recorded_by, recorded_role, correlation_id, idempotency_key
) values (
  'd1900000-0000-4000-8000-000000000025', gen_random_uuid(), now(), 'Received', '["photo"]',
  repeat('b', 64), gen_random_uuid(), 'ADMIN', 'notice-25', 'notice-25'
);

create function pg_temp.reason(n integer, p_notice text) returns text language sql as $$
  select coalesce(r->>'reason', 'phone:' || (r->>'phone'))
  from public.whatsapp_order_notice_target_v1(('d1900000-0000-4000-8000-0000000000' || n)::uuid, p_notice) r
$$;
create function pg_temp.authorize(n integer, p_company integer) returns void language sql as $$
  insert into public.whatsapp_sender_commercial_authorizations(
    contact_id, company_id, disclosure_scope, identity_evidence, authorized_by, valid_until, status)
  values (('d1900000-0000-4000-8000-0000000000' || n)::uuid, ('d1900000-0000-4000-8000-00000000000' || p_company)::uuid,
    array['sales_order'], '{"fixture":true}', gen_random_uuid(), now() + interval '1 day', 'ACTIVE');
  insert into public.whatsapp_communication_cases(id, packet_id, company_id, rule_version)
  values (('d1900000-0000-4000-8000-0000000003' || n)::uuid, ('d1900000-0000-4000-8000-0000000002' || n)::uuid,
    ('d1900000-0000-4000-8000-00000000000' || p_company)::uuid, 'fixture');
  insert into public.whatsapp_case_identities(
    id, case_id, identity_role, party_type, party_id, phone_e164, resolution_status, resolved_by, resolved_at)
  values (('d1900000-0000-4000-8000-0000000001' || n)::uuid, ('d1900000-0000-4000-8000-0000000003' || n)::uuid,
    'SUBMITTING_SENDER', 'CONTACT', ('d1900000-0000-4000-8000-0000000000' || n)::uuid, '9198190000' || n,
    'CONFIRMED', gen_random_uuid(), now());
$$;
create function pg_temp.prefer(n integer, p_status text, p_age interval) returns void language sql as $$
  insert into public.whatsapp_communication_preferences(
    identity_id, communication_class, consent_status, effective_from, reason, correlation_key)
  values (('d1900000-0000-4000-8000-0000000001' || n)::uuid, 'TRANSACTIONAL', p_status, now() - p_age,
    'fixture', gen_random_uuid()::text)
$$;

select is(pg_temp.reason(22, 'order_confirmed'), 'WA_NOTICE_PERMISSION_MISSING', 'the company phone alone is not a recipient');
select pg_temp.authorize(11, 1);
select is(pg_temp.reason(22, 'order_confirmed'), 'WA_NOTICE_PERMISSION_MISSING', 'an authorized contact still needs recorded permission');
select pg_temp.prefer(11, 'OPTED_IN', interval '2 days');
select is(
  public.whatsapp_order_notice_target_v1('d1900000-0000-4000-8000-000000000022', 'order_confirmed'),
  '{"phone":"919819000011","customer":"Notice Sweets","order_number":"NOTICE-22"}'::jsonb,
  'a permitted contact receives the order facts');

-- Evidence for each event.
select is(pg_temp.reason(21, 'order_confirmed'), 'WA_NOTICE_EVENT_NOT_PROVEN', 'a submitted order is not confirmed');
select is(pg_temp.reason(24, 'order_confirmed'), 'WA_NOTICE_EVENT_NOT_PROVEN', 'a dispatched order is past confirmation');
select is(pg_temp.reason(23, 'order_dispatched'), 'WA_NOTICE_EVENT_NOT_PROVEN', 'dispatched status without gate proof is not enough');
select is(pg_temp.reason(24, 'order_dispatched'), 'phone:919819000011', 'gate proof allows the dispatch notice');
select is(pg_temp.reason(25, 'order_dispatched'), 'WA_NOTICE_EVENT_NOT_PROVEN', 'a delivered order gets no late dispatch notice');
select is(pg_temp.reason(24, 'order_delivered'), 'WA_NOTICE_EVENT_NOT_PROVEN', 'no delivery proof, no delivery notice');
select is(pg_temp.reason(25, 'order_delivered'), 'phone:919819000011', 'delivery proof allows the delivery notice');
select throws_ok($$select pg_temp.reason(22, 'payment_reminder')$$, '22023', 'WA_ORDER_NOTICE_INVALID', 'unknown notices are refused');
select is(pg_temp.reason(99, 'order_confirmed'), 'WA_NOTICE_ORDER_NOT_FOUND', 'unknown order');

-- Permission changes.
select pg_temp.prefer(11, 'OPTED_OUT', interval '1 day');
select is(pg_temp.reason(22, 'order_confirmed'), 'WA_NOTICE_PERMISSION_MISSING', 'a later opt-out wins');
select pg_temp.prefer(11, 'OPTED_IN', interval '1 hour');
select is(pg_temp.reason(22, 'order_confirmed'), 'phone:919819000011', 'permission can be given again');

-- Recipients.
select pg_temp.authorize(12, 2);
select pg_temp.prefer(12, 'OPTED_IN', interval '1 day');
select is(pg_temp.reason(22, 'order_confirmed'), 'phone:919819000011', 'another company''s contact is not a recipient');
insert into public.whatsapp_sender_commercial_authorizations(
  contact_id, company_id, disclosure_scope, identity_evidence, authorized_by, valid_until, status)
values ('d1900000-0000-4000-8000-000000000012', 'd1900000-0000-4000-8000-000000000001',
  array['sales_order'], '{"fixture":true}', gen_random_uuid(), now() + interval '1 day', 'ACTIVE');
update public.whatsapp_communication_cases set company_id = 'd1900000-0000-4000-8000-000000000001'
where id = 'd1900000-0000-4000-8000-000000000312';
select is(pg_temp.reason(22, 'order_confirmed'), 'WA_NOTICE_RECIPIENT_AMBIGUOUS', 'two permitted contacts are not guessed between');
update public.companies set is_frozen = true where id = 'd1900000-0000-4000-8000-000000000001';
select is(pg_temp.reason(22, 'order_confirmed'), 'WA_NOTICE_COMPANY_NOT_ACTIVE', 'a frozen company gets no notices');

-- Staff record permission.
update public.companies set is_frozen = false where id = 'd1900000-0000-4000-8000-000000000001';
insert into auth.users(id, email) values
  ('d1900000-0000-4000-8000-000000000091', 'notice-admin@example.test'),
  ('d1900000-0000-4000-8000-000000000092', 'notice-none@example.test');
insert into public.users(id, email, name, role, is_active) values
  ('d1900000-0000-4000-8000-000000000091', 'notice-admin@example.test', 'Notice admin', 'admin', true),
  ('d1900000-0000-4000-8000-000000000092', 'notice-none@example.test', 'No role', 'viewer', true);
insert into public.user_role_map(user_id, role_id)
select 'd1900000-0000-4000-8000-000000000091', id from public.roles where role_key = 'admin';
create function pg_temp.sign_in(n integer) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object(
    'sub', 'd1900000-0000-4000-8000-0000000000' || n, 'role', 'authenticated', 'aal', 'aal2')::text, true)
$$;
create function pg_temp.record(n integer, p_status text, p_method text default 'PHONE_CALL', p_note text default 'Agreed on call')
returns text language sql as $$
  select public.record_whatsapp_order_notice_permission_v1(
    ('d1900000-0000-4000-8000-0000000003' || n)::uuid, p_status, p_method, p_note)->>'status'
$$;
select ok(not has_function_privilege('anon', 'public.record_whatsapp_order_notice_permission_v1(uuid,text,text,text)', 'EXECUTE'), 'anonymous users cannot record permission');
select pg_temp.sign_in(92);
select throws_ok($$select pg_temp.record(12, 'OPTED_IN')$$, '42501', 'WA_CONSENT_AUTHORITY_REQUIRED', 'staff without authority cannot record permission');
select throws_ok($$select public.get_whatsapp_order_notice_permission_v1('d1900000-0000-4000-8000-000000000312')$$, '42501', 'WA_INTAKE_READ_REQUIRED', 'or read it');
select pg_temp.sign_in(91);
select throws_ok($$select pg_temp.record(12, 'OPTED_IN', 'GUESS')$$, '22023', 'WA_CONSENT_METHOD_REQUIRED', 'how they agreed is required');
select throws_ok($$select pg_temp.record(12, 'OPTED_IN', 'EMAIL', ' ok ')$$, '22023', 'WA_CONSENT_REASON_REQUIRED', 'a note is required');
select is(pg_temp.record(12, 'OPTED_OUT'), 'OPTED_OUT', 'staff can stop order updates');
select is(pg_temp.reason(22, 'order_confirmed'), 'phone:919819000011', 'the stopped contact is no longer a recipient');
select is(pg_temp.record(12, 'OPTED_IN'), 'OPTED_IN', 'staff can record permission');
select is(pg_temp.reason(22, 'order_confirmed'), 'WA_NOTICE_RECIPIENT_AMBIGUOUS', 'recorded permission reaches the recipient check');
delete from public.whatsapp_sender_commercial_authorizations where contact_id = 'd1900000-0000-4000-8000-000000000011';
select throws_ok($$select pg_temp.record(11, 'OPTED_IN')$$, 'P0001', 'WA_NOTICE_SALES_ORDER_AUTHORITY_REQUIRED', 'permission needs sales order authority first');
insert into public.whatsapp_contact_consent_events(contact_id, consent_status, source, recorded_by, reason, occurred_at)
values ('d1900000-0000-4000-8000-000000000012', 'OPTED_OUT', 'STAFF', 'd1900000-0000-4000-8000-000000000091', 'Asked us to stop', clock_timestamp());
select throws_ok($$select pg_temp.record(12, 'OPTED_IN')$$, 'P0001', 'WA_CONTACT_OPTED_OUT', 'permission cannot override a stop request');

select * from finish();
rollback;
