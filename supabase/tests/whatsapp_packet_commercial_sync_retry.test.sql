-- Contract for 20261223110000_whatsapp_packet_commercial_sync_retry.
begin;
select plan(7);

select ok(
  (select relrowsecurity from pg_class where oid = 'public.whatsapp_packet_commercial_sync'::regclass),
  'RLS is enabled');
select ok(
  not has_table_privilege('anon', 'public.whatsapp_packet_commercial_sync', 'select')
  and not has_table_privilege('authenticated', 'public.whatsapp_packet_commercial_sync', 'select'),
  'browser roles cannot read the retry ledger');
select ok(
  has_table_privilege('service_role', 'public.whatsapp_packet_commercial_sync', 'update')
  and not has_table_privilege('service_role', 'public.whatsapp_packet_commercial_sync', 'insert'),
  'only the trigger creates rows; service_role acknowledges them');

insert into public.whatsapp_contacts(id, phone_number, customer_name)
values ('c7490000-0000-0000-0000-000000000001', '919749000001', 'C749 Sync');
insert into public.whatsapp_message_packets(id, contact_id, stitched_content, first_message_at, last_message_at)
values ('c7490000-0000-0000-0000-000000000002', 'c7490000-0000-0000-0000-000000000001', '{}', now(), now());
insert into public.whatsapp_messages(id, contact_id, direction, message_type, content, provider, provider_message_id, status)
values
  ('c7490000-0000-0000-0000-000000000011', 'c7490000-0000-0000-0000-000000000001', 'inbound', 'text', 'one', 'click2api', 'c749-sync-1', 'received'),
  ('c7490000-0000-0000-0000-000000000012', 'c7490000-0000-0000-0000-000000000001', 'inbound', 'text', 'two', 'click2api', 'c749-sync-2', 'received');

select is(
  (select count(*) from public.whatsapp_packet_commercial_sync
    where packet_id = 'c7490000-0000-0000-0000-000000000002'),
  0::bigint, 'an unstitched message records nothing');

update public.whatsapp_messages set packet_id = 'c7490000-0000-0000-0000-000000000002'
where id = 'c7490000-0000-0000-0000-000000000011';
select ok(
  (select pending and version = 1 from public.whatsapp_packet_commercial_sync
    where packet_id = 'c7490000-0000-0000-0000-000000000002'),
  'stitching records pending work');

update public.whatsapp_packet_commercial_sync set synced_version = 1
where packet_id = 'c7490000-0000-0000-0000-000000000002';
select ok(
  (select not pending from public.whatsapp_packet_commercial_sync
    where packet_id = 'c7490000-0000-0000-0000-000000000002'),
  'acknowledging the version clears it');

update public.whatsapp_messages set packet_id = 'c7490000-0000-0000-0000-000000000002'
where id = 'c7490000-0000-0000-0000-000000000012';
select ok(
  (select pending and version = 2 from public.whatsapp_packet_commercial_sync
    where packet_id = 'c7490000-0000-0000-0000-000000000002'),
  'a later message makes the packet pending again');

select * from finish();
rollback;
