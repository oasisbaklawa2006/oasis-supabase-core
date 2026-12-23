-- Contract for 20261223131000_whatsapp_reply_templates_v1.sql and 20261223132000_whatsapp_enquiry_update_template_v1.sql.
begin;
select plan(16);

select results_eq(
  $$select template_name, language_code, body_text, is_active from public.whatsapp_reply_templates$$,
  $$values ('enquiry_update', 'en',
    'Hello, this is Oasis Baklawa. We have an update on your enquiry. Please reply to this message so we can help you.', false)$$,
  'only the enquiry update is listed, and it is switched off');

insert into auth.users(id, email) values
  ('d1310000-0000-0000-0000-000000000001', 'wa-template-support@example.test'),
  ('d1310000-0000-0000-0000-000000000002', 'wa-template-none@example.test');
insert into public.users(id, email, name, role, is_active) values
  ('d1310000-0000-0000-0000-000000000001', 'wa-template-support@example.test', 'Template support', 'support_executive', true),
  ('d1310000-0000-0000-0000-000000000002', 'wa-template-none@example.test', 'No role', 'viewer', true);
insert into public.user_role_map(user_id, role_id)
select 'd1310000-0000-0000-0000-000000000001'::uuid, id from public.roles where role_key = 'support_executive';
insert into public.whatsapp_contacts(id, phone_number, customer_name)
values ('d1310000-0000-0000-0000-000000000010', '919813100010', 'Template fixture');
insert into public.whatsapp_message_packets(id, contact_id, stitched_content, first_message_at, last_message_at)
values ('d1310000-0000-0000-0000-000000000110', 'd1310000-0000-0000-0000-000000000010', '{}', now(), now());
insert into public.whatsapp_reply_templates(template_name, language_code, label, body_text, approval_reference, is_active) values
  ('fixture_follow_up', 'en', 'Follow up', 'We have an update for you. Please reply here.', 'fixture-approval', true),
  ('fixture_priced', 'en', 'Price notice', 'Your price list is ready.', 'fixture-approval', true),
  ('fixture_retired', 'en', 'Retired', 'Old wording', 'fixture-approval', false);

create function pg_temp.send(p_template text, p_key text, p_language text default 'en', p_body text default 'Client wording')
returns public.whatsapp_operator_reply_outbox language sql as $$
  select public.enqueue_whatsapp_operator_reply(
    'd1310000-0000-0000-0000-000000000110', 'd1310000-0000-0000-0000-000000000010',
    '+919813100010', p_body, p_key, null, null, 'TEMPLATE', p_template, p_language)
$$;
create function pg_temp.sign_in(p_user integer) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object(
    'sub', 'd1310000-0000-0000-0000-00000000000' || p_user, 'role', 'authenticated', 'aal', 'aal2')::text, true)
$$;

select pg_temp.sign_in(1);
select is((pg_temp.send('fixture_follow_up', 'ok')).message_body, 'We have an update for you. Please reply here.',
  'the approved wording replaces the wording the client sent');
select throws_ok($$select pg_temp.send('enquiry_update', 'early')$$, 'P0001', 'WA_TEMPLATE_NOT_APPROVED', 'the enquiry update cannot be sent while it is switched off');
update public.whatsapp_reply_templates set is_active = true where template_name = 'enquiry_update';
select is((pg_temp.send('enquiry_update', 'enquiry')).status, 'QUEUED', 'the approved enquiry update is accepted by every reply rule once switched on');
select throws_ok($$select pg_temp.send('fixture_unknown', 'unknown')$$, 'P0001', 'WA_TEMPLATE_NOT_APPROVED', 'an unlisted template is refused');
select throws_ok($$select pg_temp.send('fixture_retired', 'retired')$$, 'P0001', 'WA_TEMPLATE_NOT_APPROVED', 'an inactive template is refused');
select throws_ok($$select pg_temp.send('fixture_follow_up', 'language', 'hi')$$, 'P0001', 'WA_TEMPLATE_NOT_APPROVED', 'an unapproved language is refused');
select throws_ok($$select pg_temp.send('fixture_priced', 'priced', 'en', 'Harmless')$$, 'P0001',
  'WA6_COMMERCIAL_DISCLOSURE_REQUIRES_GOVERNED_ORDER', 'the disclosure rule reads the approved wording, not the client wording');

update public.whatsapp_reply_templates set is_active = false where template_name = 'fixture_follow_up';
select lives_ok($$select pg_temp.send('fixture_follow_up', 'ok')$$, 'a replayed key still returns the original reply');
select is((select count(*) from public.whatsapp_operator_reply_outbox where contact_id = 'd1310000-0000-0000-0000-000000000010'),
  2::bigint, 'only the accepted templates were queued');

select throws_ok($$insert into public.whatsapp_reply_templates(template_name, language_code, label, body_text, approval_reference)
  values ('fixture_variable', 'en', 'Variable', 'Hello {{1}}', 'fixture-approval')$$, '23514', null,
  'a template with placeholders cannot be listed');

set local role authenticated;
select is((select count(*) from public.whatsapp_reply_templates), 4::bigint, 'inbox staff can read the list');
select throws_ok($$update public.whatsapp_reply_templates set is_active = true$$, '42501', null, 'staff cannot change the list');
reset role;
select pg_temp.sign_in(2);
set local role authenticated;
select is((select count(*) from public.whatsapp_reply_templates), 0::bigint, 'a user without inbox access sees nothing');
reset role;
select ok(not has_table_privilege('anon', 'public.whatsapp_reply_templates', 'select'), 'anonymous callers cannot read the list');
select ok(not has_table_privilege('service_role', 'public.whatsapp_reply_templates', 'insert'), 'the service role cannot add templates');

select * from finish();
rollback;
