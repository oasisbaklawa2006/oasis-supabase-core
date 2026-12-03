-- Contract for 20261203090000_whatsapp_click2api_receipt_correlation.sql.
begin;
select plan(12);

insert into auth.users(id, email)
values ('97600000-0000-0000-0000-000000000001', 'wa-receipt@example.test');
insert into public.users(id, email, name, role, is_active)
values ('97600000-0000-0000-0000-000000000001', 'wa-receipt@example.test', 'Receipt fixture', 'admin', true);
insert into public.whatsapp_contacts(id, phone_number, customer_name)
values ('97600000-0000-0000-0000-000000000010', '919760000010', 'Receipt fixture');
insert into public.whatsapp_message_packets(id, contact_id, stitched_content, first_message_at, last_message_at)
values ('97600000-0000-0000-0000-000000000020', '97600000-0000-0000-0000-000000000010', '{}', now(), now());

insert into public.whatsapp_operator_reply_outbox(
  id, packet_id, contact_id, recipient_phone_e164, message_body, idempotency_key, created_by, status
)
select id, '97600000-0000-0000-0000-000000000020',
  '97600000-0000-0000-0000-000000000010', '+919760000010', 'Receipt fixture', id::text,
  '97600000-0000-0000-0000-000000000001', status
from (values
  ('97600000-0000-0000-0000-000000000030'::uuid, 'QUEUED'),
  ('97600000-0000-0000-0000-000000000031'::uuid, 'QUEUED'),
  ('97600000-0000-0000-0000-000000000032'::uuid, 'QUARANTINED')
) as fixtures(id, status);

select set_config('request.jwt.claims', '{"role":"service_role"}', true);
select is(public.persist_whatsapp_operator_reply_correlated_status(
  'wamid.synthetic-A', 'DELIVERED', '{}', '97600000-0000-0000-0000-000000000050'
)->>'matched', 'false', 'receipt stays unmatched until the queue acceptance is committed');

create temporary table wa_receipt_claims as
select id, lease_token from public.claim_whatsapp_operator_reply(
  'receipt-fixture', '97600000-0000-0000-0000-000000000030', 60
) union all
select id, lease_token from public.claim_whatsapp_operator_reply(
  'receipt-fixture', '97600000-0000-0000-0000-000000000031', 60
);

select throws_ok($$
  select public.complete_click2api_whatsapp_operator_reply(
    id, lease_token, '97600000-0000-0000-0000-000000000050', 401
  ) from wa_receipt_claims where id = '97600000-0000-0000-0000-000000000030'
$$, 'P0001', 'WA5_INVALID_ACCEPTANCE_HTTP_STATUS', 'non-2xx may not create acceptance evidence');
select is((public.complete_click2api_whatsapp_operator_reply(
  id, lease_token, '97600000-0000-0000-0000-000000000050', 202
)).status, 'ACCEPTED', 'queue acceptance persists independently of delivery')
from wa_receipt_claims where id = '97600000-0000-0000-0000-000000000030';
select is((select (evidence->>'provider_http_status')::integer from public.whatsapp_operator_reply_events
  where reply_id = '97600000-0000-0000-0000-000000000030' and event_type = 'PROVIDER_ACCEPTED'),
  202, 'acceptance audit records the real transport status');
select is((public.complete_whatsapp_operator_reply(
  id, lease_token, 'click2api', '97600000-0000-0000-0000-000000000051'
)).status, 'ACCEPTED', 'legacy acceptance fixture has no HTTP evidence')
from wa_receipt_claims where id = '97600000-0000-0000-0000-000000000031';

select is(public.persist_whatsapp_operator_reply_correlated_status(
  'wamid.synthetic-A', 'DELIVERED', '{}', '97600000-0000-0000-0000-000000000050'
)->>'status', 'DELIVERED', 'authentic mapping resolves delivery by the accepted queue ID');
select is(public.persist_whatsapp_operator_reply_correlated_status(
  'wamid.synthetic-A', 'READ', '{}', null
)->>'status', 'READ', 'later Meta callback resolves by the stored wamid');
select ok((select delivered_at is not null and read_at >= delivered_at
  from public.whatsapp_operator_reply_outbox where id = '97600000-0000-0000-0000-000000000030'),
  'both receipt timestamps are persisted');
select is(public.persist_whatsapp_operator_reply_correlated_status(
  'wamid.synthetic-conflict', 'READ', '{}', '97600000-0000-0000-0000-000000000050'
)->>'matched', 'false', 'a conflicting mapping cannot replace the bound wamid');
select is(public.persist_whatsapp_operator_reply_correlated_status(
  'wamid.synthetic-legacy', 'READ', '{}', '97600000-0000-0000-0000-000000000051'
)->>'matched', 'false', 'the alias path leaves historical acceptance untouched');
select is((select status from public.whatsapp_operator_reply_outbox
  where id = '97600000-0000-0000-0000-000000000032'), 'QUARANTINED', 'historical quarantine stays terminal');
select ok(not has_function_privilege('authenticated',
  'public.persist_whatsapp_operator_reply_correlated_status(text,text,jsonb,text)', 'EXECUTE'),
  'only the trusted server path can reconcile an alias');

select * from finish();
rollback;
