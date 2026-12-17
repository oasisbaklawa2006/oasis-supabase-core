-- Contract coverage for 20261217140000_product_alias_grant_hardening.
begin;
select plan(7);

select set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
set local session_replication_role = replica;
insert into auth.users(id, email) values
  ('a2240000-0000-4000-8000-000000000001', 'alias-buyer@test.invalid'),
  ('a2240000-0000-4000-8000-000000000002', 'alias-inactive@test.invalid'),
  ('a2240000-0000-4000-8000-000000000003', 'alias-admin@test.invalid')
on conflict (id) do nothing;
insert into public.users(id, role, name, is_active) values
  ('a2240000-0000-4000-8000-000000000001', 'b2b_buyer', 'Alias Buyer', true),
  ('a2240000-0000-4000-8000-000000000002', 'b2b_buyer', 'Alias Inactive', false),
  ('a2240000-0000-4000-8000-000000000003', 'ADMIN', 'Alias Admin', true)
on conflict (id) do update set is_active = excluded.is_active, role = excluded.role;
insert into public.products (id, name, category, sku, hsn_code, production_department, is_active, visible_in_catalog, is_catalogue_ready) values
  ('a2240000-0000-4000-8000-0000000000b1', 'Alias Published Product', 'sweets', 'P724-ALIAS-PUB', '2106', 'fusion_sweets', true, true, true),
  ('a2240000-0000-4000-8000-0000000000b2', 'Alias Hidden Product', 'sweets', 'P724-ALIAS-HID', '2106', 'fusion_sweets', true, false, false)
on conflict (id) do nothing;
insert into public.product_aliases (alias_text, canonical_name, product_id) values
  ('  Kaju   Katli  ', 'Alias Published Product', 'a2240000-0000-4000-8000-0000000000b1'),
  ('hidden mithai', 'Alias Hidden Product', 'a2240000-0000-4000-8000-0000000000b2');
set local session_replication_role = origin;

select ok(not exists (
  select from unnest(array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) p
  where has_table_privilege('anon','public.product_aliases',p)
), 'anon holds no table privilege');
select ok(not exists (
  select from unnest(array['INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) p
  where has_table_privilege('authenticated','public.product_aliases',p)
), 'authenticated holds no raw mutation or maintenance privilege');
select ok(has_table_privilege('service_role','public.product_aliases','SELECT')
  and has_table_privilege('service_role','public.product_aliases','INSERT'), 'service access retained');
set local request.jwt.claim.role = 'authenticated';
select set_config('request.jwt.claims', '{"role":"authenticated","sub":"a2240000-0000-4000-8000-000000000001"}', true);
set local request.jwt.claim.sub = 'a2240000-0000-4000-8000-000000000001';
set local role authenticated;
select is((select count(*) from public.product_aliases),0::bigint,'buyer sees no raw aliases');
select is((select count(*) from public.buyer_approved_product_aliases_v1()
  where alias_key = 'kaju katli' and product_id = 'a2240000-0000-4000-8000-0000000000b1'),
  1::bigint, 'buyer can still read the published alias through the RPC');
select set_config('request.jwt.claims', '{"role":"authenticated","sub":"a2240000-0000-4000-8000-000000000003"}', true);
set local request.jwt.claim.sub = 'a2240000-0000-4000-8000-000000000003';
select ok(exists (select 1 from public.product_aliases where alias_text = 'hidden mithai'), 'admin retains staff read access');
select is((public.upsert_product_alias_governed('a2240000-0000-4000-8000-0000000000b1','P104 Governed Admin Alias')).alias_text,
  'P104 Governed Admin Alias', 'admin can still write through the governed RPC');
reset role;
select * from finish();
rollback;
