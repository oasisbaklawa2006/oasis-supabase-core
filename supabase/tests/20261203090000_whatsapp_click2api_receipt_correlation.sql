-- Contract for 20261203090000_whatsapp_click2api_receipt_correlation.sql.
begin;
select plan(35);

insert into auth.users(id, email)
values ('97600000-0000-0000-0000-000000000001', 'wa-receipt@example.test');
insert into public.users(id, email, name, role, is_active)
values ('97600000-0000-0000-0000-000000000001', 'wa-receipt@example.test', 'Receipt fixture', 'admin', true);
insert into public.whatsapp_contacts(id, phone_number, customer_name)
values ('97600000-0000-0000-0000-000000000010', '919760000010', 'Receipt fixture');
-- An open 24-hour service window lets free-form replies be queued.
insert into public.whatsapp_messages(contact_id, direction, content, provider, provider_message_id, status)
values ('97600000-0000-0000-0000-000000000010', 'inbound', 'Fixture message', 'whatsapp', 'window-97600000-10', 'received');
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
  ('97600000-0000-0000-0000-000000000032'::uuid, 'QUARANTINED'),
  ('97600000-0000-0000-0000-000000000033'::uuid, 'FAILED_FINAL'),
  ('97600000-0000-0000-0000-000000000034'::uuid, 'QUEUED'),
  ('97600000-0000-0000-0000-000000000035'::uuid, 'QUEUED')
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
  'wamid.synthetic-legacy', 'ACCEPTED', '{}', '97600000-0000-0000-0000-000000000051'
)->>'updated', 'false', 'statusless bridge binds an older accepted queue without changing status');
select ok((select status = 'ACCEPTED' and delivered_at is null and read_at is null
  from public.whatsapp_operator_reply_outbox where id = '97600000-0000-0000-0000-000000000031'),
  'identity bridge alone does not fabricate delivery or read receipts');
select is(public.persist_whatsapp_operator_reply_correlated_status(
  'wamid.synthetic-legacy', 'DELIVERED', '{}', null
)->>'status', 'DELIVERED', 'later wamid-only callback resolves the older accepted queue');
select is(public.persist_whatsapp_operator_reply_correlated_status(
  'wamid.synthetic-legacy', 'READ', '{}', '97600000-0000-0000-0000-000000000050'
)->>'matched', 'false', 'a wamid must not be rebound to a different queue');
select is(public.persist_whatsapp_operator_reply_correlated_status(
  'wamid.synthetic-legacy', 'READ', '{}', '97600000-0000-0000-0000-000000000099'
)->>'matched', 'false', 'unknown explicit queue is never substituted by a wamid match');
select is((select status from public.whatsapp_operator_reply_outbox
  where id = '97600000-0000-0000-0000-000000000033'), 'FAILED_FINAL', 'historical failure stays terminal');
select is((select status from public.whatsapp_operator_reply_outbox
  where id = '97600000-0000-0000-0000-000000000032'), 'QUARANTINED', 'historical quarantine stays terminal');
select ok(not has_function_privilege('authenticated',
  'public.persist_whatsapp_operator_reply_correlated_status(text,text,jsonb,text)', 'EXECUTE'),
  'only the trusted server path can reconcile an alias');


create temporary table wa_dual_claims as
select id, lease_token from public.claim_whatsapp_operator_reply(
  'receipt-fixture', '97600000-0000-0000-0000-000000000034', 60
) union all
select id, lease_token from public.claim_whatsapp_operator_reply(
  'receipt-fixture', '97600000-0000-0000-0000-000000000035', 60
);
select is((public.complete_click2api_whatsapp_operator_reply(
  id, lease_token, 'wamid.synthetic-dual', 202, '97600000-0000-0000-0000-000000000054'
)).provider_message_id, 'wamid.synthetic-dual', 'dual-ID send retains direct wamid')
from wa_dual_claims where id = '97600000-0000-0000-0000-000000000034';
select ok(exists(select 1 from public.whatsapp_click2api_reply_receipt_ids
  where reply_id = '97600000-0000-0000-0000-000000000034'
  and queue_id = '97600000-0000-0000-0000-000000000054'
  and wamid = 'wamid.synthetic-dual'), 'queue and wamid bound during acceptance');
select is(public.persist_whatsapp_operator_reply_correlated_status(
  'wamid.synthetic-dual', 'ACCEPTED', '{}', '97600000-0000-0000-0000-000000000054'
)->>'matched', 'true', 'dual-ID bridge is idempotent');
select is(public.persist_whatsapp_operator_reply_correlated_status(
  '97600000-0000-0000-0000-000000000054', 'DELIVERED', '{}', '97600000-0000-0000-0000-000000000054'
)->>'status', 'DELIVERED', 'queue-only callback resolves dual-ID send');
select is(public.persist_whatsapp_operator_reply_correlated_status(
  'wamid.synthetic-dual', 'READ', '{}', null
)->>'status', 'READ', 'wamid-only callback resolves dual-ID send');
select ok((select delivered_at is not null and read_at >= delivered_at
  from public.whatsapp_operator_reply_outbox where id = '97600000-0000-0000-0000-000000000034'),
  'dual-ID receipt timestamps monotonic');
select throws_ok($$
  select public.complete_click2api_whatsapp_operator_reply(
    id, lease_token, 'wamid.synthetic-other', 202, '97600000-0000-0000-0000-000000000054'
  ) from wa_dual_claims where id = '97600000-0000-0000-0000-000000000035'
$$, 'P0001', 'WA5_PROVIDER_ID_CONFLICT', 'conflicting queue cannot be accepted by another reply');
select is((select status from public.whatsapp_operator_reply_outbox
  where id = '97600000-0000-0000-0000-000000000035'), 'SENDING', 'conflict rolls back acceptance');
-- Queued bridge is a mapping-only ACCEPTED event after boundary normalization.
select ok(exists(select 1 from public.whatsapp_click2api_reply_receipt_ids
  where reply_id = '97600000-0000-0000-0000-000000000031'
    and queue_id = '97600000-0000-0000-0000-000000000051'
    and wamid = 'wamid.synthetic-legacy'), 'mapping-only bridge records the alias');
-- Both completion and quarantine can be unavailable after provider send.
-- The durable pre-send fence must independently prevent another claim.
select is(public.begin_click2api_whatsapp_operator_reply_send(id,lease_token), true,
  'active lease durably fences the provider send') from wa_dual_claims
  where id = '97600000-0000-0000-0000-000000000035';
select throws_ok($$
  select public.begin_click2api_whatsapp_operator_reply_send(id,lease_token)
  from wa_dual_claims where id = '97600000-0000-0000-0000-000000000035'
$$, 'P0001', 'WA5_SEND_FENCE_REJECTED', 'same lease cannot send twice');
update public.whatsapp_operator_reply_outbox
set lease_expires_at = statement_timestamp() - interval '1 second'
where id = '97600000-0000-0000-0000-000000000035';
select is((select public.claim_whatsapp_operator_reply('second-worker',
  '97600000-0000-0000-0000-000000000035',60)), null::public.whatsapp_operator_reply_outbox,
  'expired started lease cannot be reclaimed even without either post-send write');
select ok(not has_function_privilege('authenticated',
  'public.begin_click2api_whatsapp_operator_reply_send(uuid,uuid)','EXECUTE'),
  'client cannot authorize send fence');
select is((select count(*)::integer from public.whatsapp_operator_reply_events
  where reply_id = '97600000-0000-0000-0000-000000000035' and event_type = 'PROVIDER_SEND_STARTED'),
  1,'exactly one durable start audit');
select set_config('request.jwt.claims','{"role":"authenticated","sub":"97600000-0000-0000-0000-000000000001"}',true);
select throws_ok($$
  insert into public.debug_webhooks(id,direction,wamid,raw_payload,processed,operator_receipt_verified)
  values ('97600000-0000-0000-0000-000000000080','provider_status_unmatched','wamid.forged','{"receipt_correlation_v2":true}',false,true)
$$,'42501','WA_STATUS_RECEIPT_SERVER_ONLY','staff cannot forge replay authority');
select set_config('request.jwt.claims','{"role":"service_role"}',true);
insert into public.debug_webhooks(id,direction,wamid,raw_payload,processed)
values ('97600000-0000-0000-0000-000000000081','provider_status_unmatched','wamid.trusted','{"provider_status":"read"}',false);
select is((select operator_receipt_verified from public.debug_webhooks
  where id = '97600000-0000-0000-0000-000000000081'),true,'server receipt marked by database');
select throws_ok($$
  update public.debug_webhooks set raw_payload = '{"provider_status":"delivered"}'
  where id = '97600000-0000-0000-0000-000000000081'
$$,'42501','WA_STATUS_RECEIPT_SERVER_ONLY','verified receipt identity/payload immutable');
select is((select count(*)::integer from public.debug_webhooks
  where id = '97600000-0000-0000-0000-000000000080'),0,'forged row absent');
select * from finish();
rollback;
