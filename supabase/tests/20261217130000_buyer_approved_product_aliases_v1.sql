-- Contract coverage for 20261217130000_buyer_approved_product_aliases_v1.
begin;
select plan(13);

select has_function('public', 'buyer_approved_product_aliases_v1', array[]::text[], 'alias projection exists');
select ok((select p.prosecdef and p.provolatile = 's' and p.proconfig = array['search_path=public, pg_temp'] from pg_proc p where p.oid = 'public.buyer_approved_product_aliases_v1()'::regprocedure), 'stable security definer with pinned search_path');
select ok(has_function_privilege('authenticated', 'public.buyer_approved_product_aliases_v1()', 'EXECUTE'), 'authenticated may read the projection');
select ok(not has_function_privilege('anon', 'public.buyer_approved_product_aliases_v1()', 'EXECUTE')
  and not has_function_privilege('public', 'public.buyer_approved_product_aliases_v1()', 'EXECUTE')
  and not has_function_privilege('service_role', 'public.buyer_approved_product_aliases_v1()', 'EXECUTE'), 'anon, PUBLIC and service_role have no access');

select set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
set local session_replication_role = replica;
insert into auth.users(id, email) values
  ('a2200000-0000-4000-8000-000000000001', 'alias-buyer@test.invalid'),
  ('a2200000-0000-4000-8000-000000000002', 'alias-inactive@test.invalid')
on conflict (id) do nothing;
insert into public.users(id, role, name, is_active) values
  ('a2200000-0000-4000-8000-000000000001', 'b2b_buyer', 'Alias Buyer', true),
  ('a2200000-0000-4000-8000-000000000002', 'b2b_buyer', 'Alias Inactive', false)
on conflict (id) do update set is_active = excluded.is_active, role = excluded.role;
insert into public.products (id, name, category, sku, hsn_code, production_department, is_active, visible_in_catalog, is_catalogue_ready) values
  ('a2200000-0000-4000-8000-0000000000b1', 'Alias Published Product', 'sweets', 'ALIAS-PUB', '2106', 'fusion_sweets', true, true, true),
  ('a2200000-0000-4000-8000-0000000000b2', 'Alias Hidden Product', 'sweets', 'ALIAS-HID', '2106', 'fusion_sweets', true, false, false)
on conflict (id) do nothing;
insert into public.product_aliases (alias_text, canonical_name, product_id) values
  ('  Kaju   Katli  ', 'Alias Published Product', 'a2200000-0000-4000-8000-0000000000b1'),
  ('hidden mithai', 'Alias Hidden Product', 'a2200000-0000-4000-8000-0000000000b2');
set local session_replication_role = origin;

select set_config('request.jwt.claims', json_build_object('role', 'authenticated', 'sub', 'a2200000-0000-4000-8000-000000000001')::text, true);
set local request.jwt.claim.sub = 'a2200000-0000-4000-8000-000000000001';
set local request.jwt.claim.role = 'authenticated';
set local role authenticated;

select ok(exists (select 1 from public.buyer_approved_product_aliases_v1() r where r.product_id = 'a2200000-0000-4000-8000-0000000000b1' and r.alias_key = 'kaju katli' and r.product_name = 'Alias Published Product'), 'published product alias is returned with a normalised key and the published name');
select ok(not exists (select 1 from public.buyer_approved_product_aliases_v1() r where r.product_id = 'a2200000-0000-4000-8000-0000000000b2' or r.alias_key = 'hidden mithai'), 'aliases of unpublished products are not exposed');
select is((select count(*)::int from jsonb_object_keys((select to_jsonb(r) from public.buyer_approved_product_aliases_v1() r limit 1))), 4, 'rows expose exactly four buyer-safe columns');
select ok((select array_agg(k order by k) from jsonb_object_keys((select to_jsonb(r) from public.buyer_approved_product_aliases_v1() r limit 1)) k) = array['alias_key','alias_text','product_id','product_name'], 'no id, canonical_name, created_at or audit fields leak');
select throws_ok($$insert into public.product_aliases (alias_text, canonical_name) values ('x', 'y')$$, '42501', null, 'the projection grants no write path to authenticated');

reset role;
select set_config('request.jwt.claims', json_build_object('role', 'authenticated')::text, true);
set local request.jwt.claim.sub = '';
select throws_ok($$select * from public.buyer_approved_product_aliases_v1()$$, '42501', 'ALIAS_PROJECTION_FORBIDDEN', 'a caller without a subject is rejected');

select set_config('request.jwt.claims', json_build_object('role', 'authenticated', 'sub', 'a2200000-0000-4000-8000-000000000002')::text, true);
set local request.jwt.claim.sub = 'a2200000-0000-4000-8000-000000000002';
select throws_ok($$select * from public.buyer_approved_product_aliases_v1()$$, '42501', 'ALIAS_PROJECTION_FORBIDDEN', 'a deactivated account is rejected');

select set_config('request.jwt.claims', json_build_object('role', 'anon')::text, true);
set local request.jwt.claim.sub = '';
set local request.jwt.claim.role = 'anon';
set local role anon;
select throws_ok($$select * from public.buyer_approved_product_aliases_v1()$$, '42501', null, 'anon cannot execute the projection');
reset role;

select ok((select count(*) from public.product_aliases) >= 2, 'projection did not modify the alias table');

select * from finish();
rollback;
