-- Contract coverage for 20261220120000_published_products_audience_scope_projection_v1.
begin;
select plan(13);

select has_function('public', 'published_products_v1', array[]::text[], 'published_products_v1 still exists');
select ok(lower(pg_get_function_result('public.published_products_v1()'::regprocedure)) like '%hero_media_audience text%'
  and lower(pg_get_function_result('public.published_products_v1()'::regprocedure)) like '%usage_scope text%', 'new columns are in the return contract');
select ok(lower(pg_get_function_result('public.published_products_v1()'::regprocedure)) like '%product_id uuid, sku text, product_name text%'
  and lower(pg_get_function_result('public.published_products_v1()'::regprocedure)) like '%lead_time_days integer%'
  and lower(pg_get_function_result('public.published_products_v1()'::regprocedure)) like '%created_at timestamp with time zone, hero_media_audience text, usage_scope text)', 'existing columns keep their names and order; new columns are appended');
select ok(lower(pg_get_function_result('public.published_products_v1()'::regprocedure)) not like '%fssai%'
  and lower(pg_get_function_result('public.published_products_v1()'::regprocedure)) not like '%country_of_origin%'
  and lower(pg_get_function_result('public.published_products_v1()'::regprocedure)) not like '%price%', 'no label-compliance or pricing fields leaked into the projection');
select ok((select p.prosecdef and p.provolatile = 's' and p.proconfig @> array['search_path=pg_catalog, public'] from pg_proc p where p.oid = 'public.published_products_v1()'::regprocedure), 'still stable security definer with pinned search_path');
select ok(has_function_privilege('anon', 'public.published_products_v1()', 'EXECUTE')
  and has_function_privilege('authenticated', 'public.published_products_v1()', 'EXECUTE')
  and has_function_privilege('service_role', 'public.published_products_v1()', 'EXECUTE')
  and not has_function_privilege('public', 'public.published_products_v1()', 'EXECUTE'), 'grants are restored exactly: anon, authenticated, service_role; not PUBLIC');

select set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
set local session_replication_role = replica;
insert into public.products (id, name, category, sku, hsn_code, production_department, is_active, visible_in_catalog, is_catalogue_ready, hero_image_url, usage_scope) values
  ('c6600000-0000-4000-8000-0000000000a1', 'PP Public Hero', 'sweets', 'PP-PUB', '2106', 'fusion_sweets', true, true, true, 'https://x.invalid/pp-pub.jpg', 'sellable'),
  ('c6600000-0000-4000-8000-0000000000a2', 'PP Internal Hero', 'sweets', 'PP-INTHERO', '2106', 'fusion_sweets', true, true, true, 'https://x.invalid/pp-int.jpg', 'sellable'),
  ('c6600000-0000-4000-8000-0000000000a3', 'PP No Media', 'sweets', 'PP-NOMEDIA', '2106', 'fusion_sweets', true, true, true, 'https://x.invalid/pp-none.jpg', 'sellable'),
  ('c6600000-0000-4000-8000-0000000000a4', 'PP Internal Scope', 'sweets', 'PP-INTSCOPE', '2106', 'fusion_sweets', true, true, true, 'https://x.invalid/pp-scope.jpg', 'internal_only');
insert into public.product_media (product_id, file_url, type, status, audience) values
  ('c6600000-0000-4000-8000-0000000000a1', 'https://x.invalid/pp-pub.jpg', 'lifestyle', 'approved', 'consumer_catalogue'),
  ('c6600000-0000-4000-8000-0000000000a2', 'https://x.invalid/pp-int.jpg', 'lifestyle', 'approved', 'internal_only'),
  ('c6600000-0000-4000-8000-0000000000a3', 'https://x.invalid/other.jpg', 'lifestyle', 'approved', 'consumer_catalogue'),
  ('c6600000-0000-4000-8000-0000000000a1', 'https://x.invalid/pp-pub.jpg', 'lifestyle', 'raw', 'internal_only');
set local session_replication_role = origin;

select is((select hero_media_audience from public.published_products_v1() where sku = 'PP-PUB'), 'consumer_catalogue', 'hero matching an approved consumer_catalogue media row reports that audience (an unapproved duplicate is ignored)');
select is((select hero_media_audience from public.published_products_v1() where sku = 'PP-INTHERO'), 'internal_only', 'a hero whose media row is internal_only is labelled internal_only for the consumer to act on');
select is((select hero_media_audience from public.published_products_v1() where sku = 'PP-NOMEDIA'), null, 'no matching approved media row gives NULL, not a guessed audience');
select is((select usage_scope from public.published_products_v1() where sku = 'PP-PUB'), 'sellable', 'usage_scope is exposed');
select ok(not exists (select 1 from public.published_products_v1() where sku = 'PP-INTSCOPE'), 'internal_only products remain excluded from the projection');
select is((select hero_image_url from public.published_products_v1() where sku = 'PP-INTHERO'), null, 'hero_image_url is withheld for internal_only media (superseded by 20261221090000 fail-closed hardening)');

set local role anon;
select ok(exists (select 1 from public.published_products_v1() where sku = 'PP-PUB'), 'anon can still read the projection');
reset role;

select * from finish();
rollback;
