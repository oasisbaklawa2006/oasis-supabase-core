-- Contract test for supabase/migrations/20261231160000_whatsapp_knowledge_admin_publish_v1.sql
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(12);

insert into auth.users (id, email) values
  ('8a000000-0000-4000-8000-000000000001', 'kn-admin@example.test'),
  ('8a000000-0000-4000-8000-000000000002', 'kn-staff@example.test'),
  ('8a000000-0000-4000-8000-000000000003', 'kn-buyer@example.test')
on conflict do nothing;
insert into public.users (id, email, role, is_active) values
  ('8a000000-0000-4000-8000-000000000001', 'kn-admin@example.test', 'SUPER_ADMIN', true),
  ('8a000000-0000-4000-8000-000000000002', 'kn-staff@example.test', 'SALES_EXECUTIVE', true),
  ('8a000000-0000-4000-8000-000000000003', 'kn-buyer@example.test', 'BUYER', true)
on conflict (id) do update set role = excluded.role, is_active = excluded.is_active;

insert into public.whatsapp_intelligence_knowledge_snapshots
  (id, schema_version, source_catalogue_version_ids, knowledge, content_checksum, created_by, lifecycle,
   reviewed_by, reviewed_at, approved_by, approved_at) values
  ('8b000000-0000-4000-8000-000000000001', 'wa-knowledge/v1', '{}', '{"sku_map":{"A":{},"B":{}},"aliases":{"a":"A"}}', repeat('1', 64),
   '8a000000-0000-4000-8000-000000000002', 'APPROVED', '8a000000-0000-4000-8000-000000000001', now(), '8a000000-0000-4000-8000-000000000001', now()),
  ('8b000000-0000-4000-8000-000000000002', 'wa-knowledge/v1', '{}',
   jsonb_build_object('sku_map', (select jsonb_object_agg('S' || n, '{}'::jsonb) from generate_series(1, 401) n)), repeat('2', 64),
   '8a000000-0000-4000-8000-000000000002', 'APPROVED', '8a000000-0000-4000-8000-000000000001', now(), '8a000000-0000-4000-8000-000000000001', now()),
  ('8b000000-0000-4000-8000-000000000003', 'wa-knowledge/v1', '{}', '{"sku_map":{"A":{}}}', repeat('3', 64),
   '8a000000-0000-4000-8000-000000000002', 'DRAFT', null, null, null, null);

select ok(not has_function_privilege('anon', 'public.whatsapp_list_intelligence_knowledge_v1()', 'execute'), 'anon cannot list');
select ok(not has_function_privilege('anon', 'public.whatsapp_admin_activate_intelligence_knowledge_v1(uuid)', 'execute'), 'anon cannot activate');

select set_config('request.jwt.claims', '{"sub":"8a000000-0000-4000-8000-000000000003","role":"authenticated"}', true);
select throws_ok($$select * from public.whatsapp_list_intelligence_knowledge_v1()$$, '42501', 'KNOWLEDGE_FORBIDDEN', 'a buyer cannot list');

select set_config('request.jwt.claims', '{"sub":"8a000000-0000-4000-8000-000000000002","role":"authenticated"}', true);
select results_eq(
  $$select lifecycle, product_count, alias_count, created_by_me, can_activate
    from public.whatsapp_list_intelligence_knowledge_v1() where id = '8b000000-0000-4000-8000-000000000001'$$,
  $$values ('APPROVED'::text, 2, 1, true, false)$$, 'staff see the counts, and cannot activate');
select throws_ok($$select public.whatsapp_admin_activate_intelligence_knowledge_v1('8b000000-0000-4000-8000-000000000001')$$,
  '42501', 'KNOWLEDGE_FORBIDDEN', 'staff who are not admin cannot activate');

select set_config('request.jwt.claims', '{"sub":"8a000000-0000-4000-8000-000000000001","role":"authenticated"}', true);
select throws_ok($$select public.whatsapp_admin_activate_intelligence_knowledge_v1('8b000000-0000-4000-8000-000000000003')$$,
  '55000', 'only approved knowledge can become active', 'a draft cannot be activated');
select throws_ok($$select public.whatsapp_admin_activate_intelligence_knowledge_v1('8b000000-0000-4000-8000-000000000002')$$,
  '22023', 'KNOWLEDGE_TOO_LARGE_FOR_WORKER', 'a list the worker cannot take is refused');
select lives_ok($$select public.whatsapp_admin_activate_intelligence_knowledge_v1('8b000000-0000-4000-8000-000000000001')$$, 'an admin activates an approved list');
select is((select lifecycle from public.whatsapp_intelligence_knowledge_snapshots where id = '8b000000-0000-4000-8000-000000000001'), 'ACTIVE', 'it is now the live list');
select is((select can_activate from public.whatsapp_list_intelligence_knowledge_v1() where id = '8b000000-0000-4000-8000-000000000001'), false, 'the live list offers no activation');
select lives_ok($$select public.whatsapp_admin_activate_intelligence_knowledge_v1('8b000000-0000-4000-8000-000000000001')$$, 'activating again changes nothing');
select ok(not has_table_privilege('authenticated', 'public.whatsapp_intelligence_knowledge_snapshots', 'select,insert,update,delete'), 'signed-in users still have no direct table access');

select * from finish();
rollback;
