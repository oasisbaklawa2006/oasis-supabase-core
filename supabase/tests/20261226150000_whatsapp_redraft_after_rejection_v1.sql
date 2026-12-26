begin;
-- SQL contract for migrations 20261226150000 (new draft after a rejection) and 20261226160000 (help request owner)
select plan(12);
select set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);

insert into auth.users (id, email) values ('c9150000-0000-4000-8000-000000000001', 'redraft-admin@example.test');
insert into public.users (id, email, role, is_active) values
  ('c9150000-0000-4000-8000-000000000001', 'redraft-admin@example.test', 'admin', true)
on conflict (id) do update set role = excluded.role, is_active = true;
insert into public.user_role_map (user_id, role_id)
  select 'c9150000-0000-4000-8000-000000000001', id from public.roles where role_key = 'admin'
  on conflict do nothing;
insert into public.whatsapp_contacts (id, phone_number) values ('c9150000-0000-4000-8000-000000000011', '919391500001');
insert into public.whatsapp_message_packets (id, contact_id, stitched_content, first_message_at, last_message_at) values
  ('c9150000-0000-4000-8000-000000000021', 'c9150000-0000-4000-8000-000000000011', '{}', now() at time zone 'UTC', now() at time zone 'UTC');
insert into public.whatsapp_messages (packet_id, contact_id, provider, direction, content, provider_message_id) values
  ('c9150000-0000-4000-8000-000000000021', 'c9150000-0000-4000-8000-000000000011', 'click2api', 'inbound', '3 kg', 'redraft-m1');
insert into public.whatsapp_inbound_messages (id, sender_phone, message_body, provider_message_id) values
  ('c9150000-0000-4000-8000-000000000041', '919391500001', '3 kg', 'redraft-m1');
insert into public.whatsapp_potential_orders (id, source_message_id, sender_key, source_fingerprint, provider_message_id, first_received_at, last_evidence_at)
values ('c9150000-0000-4000-8000-000000000051', 'c9150000-0000-4000-8000-000000000041', '919391500001', 'redraft', 'redraft-m1', now(), now())
on conflict do nothing;
create temp table po as select id from public.whatsapp_potential_orders
  where source_message_id = 'c9150000-0000-4000-8000-000000000041' limit 1;
grant select on po to authenticated;

insert into public.sales_order_drafts (id, packet_id, extraction_request_key, status, potential_order_id) values
  ('c9150000-0000-4000-8000-000000000061', 'c9150000-0000-4000-8000-000000000021', 'k1', 'REJECTED', (select id from po));
insert into public.sales_order_drafts (id, packet_id, extraction_request_key, status) values
  ('c9150000-0000-4000-8000-000000000062', 'c9150000-0000-4000-8000-000000000021', 'k2', 'AI_DRAFT');

select set_config('request.jwt.claims', json_build_object('role', 'authenticated', 'aal', 'aal2',
  'sub', 'c9150000-0000-4000-8000-000000000001')::text, true);
select lives_ok($$select public.link_whatsapp_potential_order_draft((select id from po), 'c9150000-0000-4000-8000-000000000062')$$,
  'a new draft links after the first was rejected');
select is((select count(*)::int from public.sales_order_drafts where potential_order_id = (select id from po)), 2,
  'the rejected draft keeps its link');

select set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
select throws_ok($$update public.sales_order_drafts set status = 'AI_DRAFT' where id = 'c9150000-0000-4000-8000-000000000061'$$,
  '23505', null, 'two live drafts for one order are still refused');
insert into public.whatsapp_message_packets (id, contact_id, stitched_content, first_message_at, last_message_at) values
  ('c9150000-0000-4000-8000-000000000022', 'c9150000-0000-4000-8000-000000000011', '{}', now() at time zone 'UTC', now() at time zone 'UTC');
insert into public.sales_order_drafts (id, packet_id, extraction_request_key, status) values
  ('c9150000-0000-4000-8000-000000000063', 'c9150000-0000-4000-8000-000000000022', 'k3', 'AI_DRAFT');
select set_config('request.jwt.claims', json_build_object('role', 'authenticated', 'aal', 'aal2',
  'sub', 'c9150000-0000-4000-8000-000000000001')::text, true);
select throws_ok($$select public.link_whatsapp_potential_order_draft((select id from po), 'c9150000-0000-4000-8000-000000000063')$$,
  'P0001', 'WA3_DRAFT_LINK_CONFLICT', 'a third draft is refused while the second is live');

-- A help request on a message nobody owns.
insert into public.whatsapp_communication_cases (id, packet_id, case_type, status, rule_version) values
  ('c9150000-0000-4000-8000-000000000031', 'c9150000-0000-4000-8000-000000000021', 'ENQUIRY', 'OPEN', 't');
select lives_ok($$select public.whatsapp_escalate_case('c9150000-0000-4000-8000-000000000031', 2, 'Needs a manager price',
  'FINANCE', now() + interval '2 hours', null, null, 'k-help-1')$$, 'help can be asked for without an owner');
select is((select accountability_status || ' ' || accountable_team || ' ' || accountable_owner_id::text
    from public.whatsapp_communication_cases where id = 'c9150000-0000-4000-8000-000000000031'),
  'ESCALATED FINANCE c9150000-0000-4000-8000-000000000001', 'the person asking owns it, with the team that was asked');
select lives_ok($$select public.whatsapp_escalate_case('c9150000-0000-4000-8000-000000000031', 3, 'Still waiting for it',
  'SALES', now() + interval '1 hour', null, null, 'k-help-2')$$, 'help can be asked for again');
select is((select accountable_team || ' ' || accountable_owner_id::text
    from public.whatsapp_communication_cases where id = 'c9150000-0000-4000-8000-000000000031'),
  'FINANCE c9150000-0000-4000-8000-000000000001', 'an existing owner and team are kept');
select public.whatsapp_resolve_case_escalation(id, 'First one answered', 'k-solve-1') from public.whatsapp_case_escalations
  where case_id = 'c9150000-0000-4000-8000-000000000031' and escalation_level = 2;
select is((select accountability_status from public.whatsapp_communication_cases where id = 'c9150000-0000-4000-8000-000000000031'),
  'ESCALATED', 'one request solved, one still open');
select public.whatsapp_resolve_case_escalation(id, 'Second one answered', 'k-solve-2') from public.whatsapp_case_escalations
  where case_id = 'c9150000-0000-4000-8000-000000000031' and escalation_level = 3;
select is((select accountability_status || ' ' || accountable_team from public.whatsapp_communication_cases where id = 'c9150000-0000-4000-8000-000000000031'),
  'ASSIGNED FINANCE', 'all solved: the case is its owner''s again');
select ok(not has_function_privilege('anon', 'public.whatsapp_escalate_case(uuid,integer,text,text,timestamptz,uuid,uuid,text)', 'execute'),
  'visitors cannot ask for help on a case');
select ok(not has_function_privilege('anon', 'public.link_whatsapp_potential_order_draft(uuid,uuid)', 'execute'),
  'or link a draft');

select * from finish();
rollback;
