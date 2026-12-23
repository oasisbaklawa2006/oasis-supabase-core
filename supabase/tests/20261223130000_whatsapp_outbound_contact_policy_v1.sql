-- Contract for 20261223130000_whatsapp_outbound_contact_policy_v1.sql.
begin;
select plan(49);

insert into auth.users(id, email) values
  ('d1300000-0000-0000-0000-000000000001', 'wa-policy-admin@example.test'),
  ('d1300000-0000-0000-0000-000000000002', 'wa-policy-support@example.test'),
  ('d1300000-0000-0000-0000-000000000003', 'wa-policy-none@example.test');
insert into public.users(id, email, name, role, is_active) values
  ('d1300000-0000-0000-0000-000000000001', 'wa-policy-admin@example.test', 'Policy admin', 'admin', true),
  ('d1300000-0000-0000-0000-000000000002', 'wa-policy-support@example.test', 'Policy support', 'support_executive', true),
  ('d1300000-0000-0000-0000-000000000003', 'wa-policy-none@example.test', 'No role', 'viewer', true);
insert into public.user_role_map(user_id, role_id)
select 'd1300000-0000-0000-0000-000000000001'::uuid, id from public.roles where role_key = 'admin'
union all
select 'd1300000-0000-0000-0000-000000000002'::uuid, id from public.roles where role_key = 'support_executive';

-- 10 open window, 11 closed window, 12 never wrote, 13 texts STOP, 14 staff opt-out.
insert into public.whatsapp_contacts(id, phone_number, customer_name)
select ('d1300000-0000-0000-0000-0000000000' || n)::uuid, '9198130000' || n, 'Policy fixture ' || n
from generate_series(10, 14) n;
insert into public.whatsapp_message_packets(id, contact_id, stitched_content, first_message_at, last_message_at)
select ('d1300000-0000-0000-0000-0000000001' || n)::uuid, ('d1300000-0000-0000-0000-0000000000' || n)::uuid, '{}', now(), now()
from generate_series(10, 14) n;
insert into public.whatsapp_messages(
  contact_id, direction, message_type, content, provider, provider_message_id, status, message_timestamp, created_at
)
select ('d1300000-0000-0000-0000-0000000000' || n)::uuid, 'inbound', 'text', 'Need baklava', 'whatsapp',
  'wa-policy-in-' || n, 'received', (now() at time zone 'utc') - age, (now() at time zone 'utc') - age
from (values (10, interval '23 hours 59 minutes'), (11, interval '24 hours 1 minute'),
  (13, interval '1 hour'), (14, interval '1 hour')) v(n, age);

insert into public.whatsapp_reply_templates(template_name, language_code, label, body_text, approval_reference)
values ('order_update', 'en', 'Order update', 'We have an update for you', 'fixture-approval');

create function pg_temp.enqueue(n integer, p_key text, p_type text default 'TEXT')
returns public.whatsapp_operator_reply_outbox language sql as $$
  select public.enqueue_whatsapp_operator_reply(
    ('d1300000-0000-0000-0000-0000000001' || n)::uuid, ('d1300000-0000-0000-0000-0000000000' || n)::uuid,
    '+9198130000' || n, 'Thank you, we are checking', p_key, null, null, p_type,
    case p_type when 'TEMPLATE' then 'order_update' end, case p_type when 'TEMPLATE' then 'en' end)
$$;
create function pg_temp.sign_in(p_user integer) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object(
    'sub', 'd1300000-0000-0000-0000-00000000000' || p_user, 'role', 'authenticated', 'aal', 'aal2')::text, true)
$$;
create function pg_temp.as_service() returns void language sql as $$
  select set_config('request.jwt.claims', '{"role":"service_role"}', true)
$$;

-- Keyword recognition.
select is(public.whatsapp_consent_keyword_v1(k), expected, 'keyword: ' || k)
from (values ('STOP', 'OPTED_OUT'), (' stop. ', 'OPTED_OUT'), ('Opt-out', 'OPTED_OUT'),
  ('unsubscribe', 'OPTED_OUT'), ('Start', 'OPTED_IN'),
  ('stop the cashew order', null), ('Please start dispatch', null), ('बंद STOP', null)) v(k, expected);
select is(public.whatsapp_consent_keyword_v1(null), null, 'media without text is not a keyword');

-- Service window.
select pg_temp.sign_in(1);
select lives_ok($$select pg_temp.enqueue(10, 'open')$$, 'free text is accepted inside 24 hours');
select throws_ok($$select pg_temp.enqueue(11, 'closed')$$, 'P0001', 'WA_SERVICE_WINDOW_CLOSED',
  'free text is refused after 24 hours');
select throws_ok($$select pg_temp.enqueue(12, 'never')$$, 'P0001', 'WA_SERVICE_WINDOW_CLOSED',
  'free text is refused when the contact never wrote');
select is((select count(*) from public.whatsapp_operator_reply_outbox where idempotency_key in ('closed', 'never')),
  0::bigint, 'a refused reply leaves no queued work');
select lives_ok($$select pg_temp.enqueue(11, 'template', 'TEMPLATE')$$, 'a template is allowed outside the window');
select ok((public.get_whatsapp_reply_policy_v1('d1300000-0000-0000-0000-000000000010')->>'free_text_block') is null,
  'the composer sees an open window');
select is(public.get_whatsapp_reply_policy_v1('d1300000-0000-0000-0000-000000000011')->>'free_text_block',
  'WA_SERVICE_WINDOW_CLOSED', 'the composer sees a closed window');
select is((public.get_whatsapp_reply_policy_v1('d1300000-0000-0000-0000-000000000010')->>'window_expires_at')::timestamptz,
  now() + interval '1 minute', 'the window ends 24 hours after the last inbound message');

insert into public.whatsapp_messages(contact_id, direction, message_type, content, provider, provider_message_id,
  status, message_timestamp, created_at)
values ('d1300000-0000-0000-0000-000000000012', 'inbound', 'text', 'Late', 'whatsapp', 'wa-policy-future', 'received',
  (now() at time zone 'utc') + interval '3 days', (now() at time zone 'utc') - interval '25 hours');
select throws_ok($$select pg_temp.enqueue(12, 'future')$$, 'P0001', 'WA_SERVICE_WINDOW_CLOSED',
  'a sender clock in the future cannot extend the window');

-- STOP from the customer.
select lives_ok($$select pg_temp.enqueue(13, 'before-stop')$$, 'reply queued before STOP');
insert into public.whatsapp_messages(contact_id, direction, message_type, content, provider, provider_message_id, status)
values ('d1300000-0000-0000-0000-000000000013', 'outbound', 'text', 'STOP', 'whatsapp', 'wa-policy-own-stop', 'sent');
select is_empty($$select 1 from public.whatsapp_contact_consent_events
  where contact_id = 'd1300000-0000-0000-0000-000000000013'$$, 'our own outbound text is never consent');
insert into public.whatsapp_messages(contact_id, direction, message_type, content, provider, provider_message_id, status)
values ('d1300000-0000-0000-0000-000000000013', 'inbound', 'text', 'Stop', 'whatsapp', 'wa-policy-stop', 'received');
select results_eq($$select consent_status, source from public.whatsapp_contact_consent_events
  where contact_id = 'd1300000-0000-0000-0000-000000000013'$$,
  $$values ('OPTED_OUT'::text, 'CUSTOMER_KEYWORD'::text)$$, 'STOP is recorded once with its source');
select throws_ok($$select pg_temp.enqueue(13, 'after-stop')$$, 'P0001', 'WA_CONTACT_OPTED_OUT', 'text after STOP is refused');
select throws_ok($$select pg_temp.enqueue(13, 'after-stop-template', 'TEMPLATE')$$, 'P0001', 'WA_CONTACT_OPTED_OUT',
  'a template after STOP is refused');
select lives_ok($$select pg_temp.enqueue(13, 'before-stop')$$, 'an idempotent replay still returns the original row');

-- Claim re-checks, and one blocked row does not hold up the queue.
select pg_temp.as_service();
select is((select id from public.claim_whatsapp_operator_reply('policy-worker',
  (select id from public.whatsapp_operator_reply_outbox where idempotency_key = 'before-stop'), 60)),
  null::uuid, 'a reply queued before STOP is not handed to a worker');
select results_eq($$select status, last_error_code from public.whatsapp_operator_reply_outbox
  where idempotency_key = 'before-stop'$$, $$values ('FAILED_FINAL'::text, 'WA_CONTACT_OPTED_OUT'::text)$$,
  'the blocked reply ends with a visible reason');
select is((select count(*) from public.whatsapp_operator_reply_events e
  join public.whatsapp_operator_reply_outbox r on r.id = e.reply_id
  where r.idempotency_key = 'before-stop' and e.event_type = 'BLOCKED_BY_CONTACT_POLICY'), 1::bigint,
  'the block is audited');
update public.whatsapp_messages set message_timestamp = message_timestamp - interval '1 hour',
  created_at = created_at - interval '1 hour' where provider_message_id = 'wa-policy-in-10';
update public.whatsapp_operator_reply_outbox set created_at = now() - interval '2 hours' where idempotency_key = 'open';
select is((select idempotency_key from public.claim_whatsapp_operator_reply('policy-worker', null, 60)), 'template',
  'a reply whose window closed while queued is skipped and the next one is claimed');
select is((select last_error_code from public.whatsapp_operator_reply_outbox where idempotency_key = 'open'),
  'WA_SERVICE_WINDOW_CLOSED', 'the expired reply records why it was not sent');

-- Automatic receipts never break packet processing.
select lives_ok($$select public.enqueue_governed_whatsapp_autonomous_reply(
  'd1300000-0000-0000-0000-000000000113', 'd1300000-0000-0000-0000-000000000013', '+919813000013',
  'We have received your message.', 'auto-stop', 'NON_ORDER_RECEIPT')$$, 'an automatic receipt does not raise');
select results_eq($$select status, quarantine_reason from public.whatsapp_operator_reply_outbox
  where idempotency_key = 'auto-stop'$$, $$values ('QUARANTINED'::text, 'WA_CONTACT_OPTED_OUT'::text)$$,
  'the automatic receipt is quarantined instead');

-- Legacy direct senders.
select is(public.whatsapp_phone_send_block_v1('98130000' || '13'), 'WA_CONTACT_OPTED_OUT', 'ten-digit phone resolves to the contact');
select is(public.whatsapp_phone_send_block_v1('+91 98130 00014'), null, 'an open window permits a direct send');
select is(public.whatsapp_phone_send_block_v1('919999900000'), 'WA_SERVICE_WINDOW_CLOSED', 'an unknown phone is outside the window');

-- Staff-recorded consent.
select pg_temp.sign_in(2);
select throws_ok($$select public.record_whatsapp_contact_consent_v1('d1300000-0000-0000-0000-000000000013', 'OPTED_IN', 'Customer asked by phone')$$,
  '42501', 'WA_CONSENT_AUTHORITY_REQUIRED', 'support cannot reverse an opt-out');
select lives_ok($$select public.record_whatsapp_contact_consent_v1('d1300000-0000-0000-0000-000000000014', 'OPTED_OUT', 'Customer asked by phone')$$,
  'support can record an opt-out');
select pg_temp.sign_in(1);
select throws_ok($$select public.record_whatsapp_contact_consent_v1('d1300000-0000-0000-0000-000000000013', 'OPTED_IN', ' ')$$,
  '22023', 'WA_CONSENT_REASON_REQUIRED', 'reversing an opt-out needs a reason');
select is(public.record_whatsapp_contact_consent_v1('d1300000-0000-0000-0000-000000000013', 'OPTED_IN', 'Customer asked by phone')->>'opted_out',
  'false', 'an administrator can reverse an opt-out');
select pg_temp.sign_in(3);
select throws_ok($$select public.get_whatsapp_reply_policy_v1('d1300000-0000-0000-0000-000000000013')$$,
  '42501', 'WA_INTAKE_READ_REQUIRED', 'policy is hidden from users without inbox access');

-- One phone saved as two contacts: 15 and 16 share a number.
select pg_temp.as_service();
insert into public.whatsapp_contacts(id, phone_number, customer_name) values
  ('d1300000-0000-0000-0000-000000000015', '919813000015', 'Duplicate A'),
  ('d1300000-0000-0000-0000-000000000016', '+91 98130 00015', 'Duplicate B'),
  ('d1300000-0000-0000-0000-000000000017', '919813000017', 'Case opt-out');
insert into public.whatsapp_message_packets(id, contact_id, stitched_content, first_message_at, last_message_at)
select ('d1300000-0000-0000-0000-0000000001' || n)::uuid, ('d1300000-0000-0000-0000-0000000000' || n)::uuid, '{}', now(), now()
from generate_series(15, 17) n;
insert into public.whatsapp_messages(contact_id, direction, message_type, content, provider, provider_message_id, status,
  message_timestamp, created_at)
select ('d1300000-0000-0000-0000-0000000000' || n)::uuid, 'inbound', 'text', 'Need baklava', 'whatsapp',
  'wa-policy-in-' || n, 'received', (now() at time zone 'utc') - interval '1 hour', (now() at time zone 'utc') - interval '1 hour'
from generate_series(16, 17) n;
select is(public.whatsapp_contact_send_block_v1('d1300000-0000-0000-0000-000000000015', 'TEXT'), null,
  'a message on either row opens the window for the phone');
select lives_ok($$select public.enqueue_governed_whatsapp_autonomous_reply(
  'd1300000-0000-0000-0000-000000000115', 'd1300000-0000-0000-0000-000000000015', '+919813000015',
  'We have received your message.', 'auto-duplicate', 'NON_ORDER_RECEIPT')$$, 'an automatic reply is queued before STOP');
insert into public.whatsapp_messages(contact_id, direction, message_type, content, provider, provider_message_id, status)
values ('d1300000-0000-0000-0000-000000000016', 'inbound', 'text', 'STOP', 'whatsapp', 'wa-policy-stop-16', 'received');
select results_eq($$select public.whatsapp_contact_send_block_v1('d1300000-0000-0000-0000-000000000015', t)
  from unnest(array['TEXT', 'TEMPLATE']) t$$,
  $$values ('WA_CONTACT_OPTED_OUT'::text), ('WA_CONTACT_OPTED_OUT'::text)$$, 'STOP on one row blocks the other row');
select is((select id from public.claim_whatsapp_operator_reply('policy-worker',
  (select id from public.whatsapp_operator_reply_outbox where idempotency_key = 'auto-duplicate'), 60)),
  null::uuid, 'the waiting automatic reply is not handed to a worker');
select results_eq($$select status, quarantine_reason, quarantine_evidence->>'disposition', quarantined_at is not null
  from public.whatsapp_operator_reply_outbox where idempotency_key = 'auto-duplicate'$$,
  $$values ('QUARANTINED'::text, 'WA_CONTACT_OPTED_OUT'::text, 'DO_NOT_SEND'::text, true)$$,
  'an automatic reply blocked at claim time is quarantined');
insert into public.whatsapp_contact_consent_events(contact_id, consent_status, source, recorded_by, reason, occurred_at)
select ('d1300000-0000-0000-0000-0000000000' || n)::uuid, status, 'STAFF', 'd1300000-0000-0000-0000-000000000001',
  'Tie fixture', now() + interval '1 minute'
from (values (15, 'OPTED_OUT'), (16, 'OPTED_IN')) v(n, status);
select ok((select opted_out from public.whatsapp_contact_policy_v1('d1300000-0000-0000-0000-000000000016')),
  'on a tie between two rows the opt-out wins');

-- Case-level opt-out on an identity that stores digits only.
insert into public.whatsapp_communication_cases(id, packet_id, case_type, status, source_channel, rule_version)
values ('d1300000-0000-0000-0000-000000000217', 'd1300000-0000-0000-0000-000000000117', 'ENQUIRY', 'OPEN', 'WHATSAPP', 'fixture');
insert into public.whatsapp_case_identities(id, case_id, identity_role, party_type, phone_e164)
values ('d1300000-0000-0000-0000-000000000317', 'd1300000-0000-0000-0000-000000000217', 'SUBMITTING_SENDER', 'CONTACT', '919813000017');
insert into public.whatsapp_communication_preferences(identity_id, communication_class, consent_status, effective_from, reason, correlation_key)
values ('d1300000-0000-0000-0000-000000000317', 'SERVICE', 'OPTED_OUT', now() - interval '1 minute', 'Fixture', 'policy-17');
select results_eq($$select public.whatsapp_contact_send_block_v1('d1300000-0000-0000-0000-000000000017', t)
  from unnest(array['TEXT', 'TEMPLATE']) t$$,
  $$values ('WA_CONTACT_OPTED_OUT'::text), ('WA_CONTACT_OPTED_OUT'::text)$$, 'a case-level opt-out blocks text and templates');

-- Boundaries.
select throws_ok($$update public.whatsapp_contact_consent_events set consent_status = 'OPTED_IN'$$,
  'P0001', 'WhatsApp lifecycle evidence is append-only', 'consent history cannot be rewritten');
select is_empty($$select 1 from information_schema.role_table_grants
  where table_name = 'whatsapp_contact_consent_events' and grantee in ('anon', 'authenticated', 'service_role')
    and privilege_type <> 'SELECT'$$, 'clients cannot write the ledger directly');
select is_empty($$select 1 from information_schema.role_routine_grants
  where routine_schema = 'public' and grantee in ('PUBLIC', 'anon', 'authenticated')
    and routine_name in ('claim_whatsapp_operator_reply', 'whatsapp_phone_send_block_v1',
      'whatsapp_contact_policy_v1', 'whatsapp_contact_send_block_v1',
      'whatsapp_phone_digits_v1')$$, 'internal functions stay internal');

select * from finish();
rollback;
