-- Contract coverage for 20261221090000_published_products_hero_internal_only_failclosed_v1.
begin;
select plan(11);

select ok((select p.prosecdef and p.provolatile = 's' and p.proconfig @> array['search_path=pg_catalog, public'] from pg_proc p where p.oid = 'public.published_products_v1()'::regprocedure), 'still stable security definer with pinned search_path');
select ok(has_function_privilege('anon', 'public.published_products_v1()', 'EXECUTE')
  and has_function_privilege('authenticated', 'public.published_products_v1()', 'EXECUTE')
  and has_function_privilege('service_role', 'public.published_products_v1()', 'EXECUTE')
  and not has_function_privilege('public', 'public.published_products_v1()', 'EXECUTE'), 'grants unchanged: anon, authenticated, service_role; not PUBLIC');
select ok(lower(pg_get_function_result('public.published_products_v1()'::regprocedure)) like '%hero_media_audience text, usage_scope text)', 'return contract unchanged (19 columns, new two last)');

select set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
set local session_replication_role = replica;
insert into public.products (id, name, category, sku, hsn_code, production_department, is_active, visible_in_catalog, is_catalogue_ready, hero_image_url, image_url, usage_scope) values
  ('c6a00000-0000-4000-8000-0000000000a1', 'FC Public', 'sweets', 'FC-PUB', '2106', 'fusion_sweets', true, true, true, 'https://x.invalid/fc-pub.jpg', null, 'sellable'),
  ('c6a00000-0000-4000-8000-0000000000a2', 'FC Internal', 'sweets', 'FC-INT', '2106', 'fusion_sweets', true, true, true, 'https://x.invalid/fc-int.jpg', null, 'sellable'),
  ('c6a00000-0000-4000-8000-0000000000a3', 'FC Legacy', 'sweets', 'FC-LEGACY', '2106', 'fusion_sweets', true, true, true, 'https://x.invalid/fc-legacy.jpg', null, 'sellable'),
  ('c6a00000-0000-4000-8000-0000000000a4', 'FC Shared URL', 'sweets', 'FC-SHARED', '2106', 'fusion_sweets', true, true, true, 'https://x.invalid/fc-int.jpg', null, 'sellable'),
  ('c6a00000-0000-4000-8000-0000000000a5', 'FC Image Fallback', 'sweets', 'FC-FALLBACK', '2106', 'fusion_sweets', true, true, true, null, 'https://x.invalid/fc-int.jpg', 'sellable'),
  ('c6a00000-0000-4000-8000-0000000000a6', 'FC Unapproved Dup', 'sweets', 'FC-UNAPPR', '2106', 'fusion_sweets', true, true, true, 'https://x.invalid/fc-unappr.jpg', null, 'sellable');
insert into public.product_media (product_id, file_url, type, status, audience) values
  ('c6a00000-0000-4000-8000-0000000000a1', 'https://x.invalid/fc-pub.jpg', 'lifestyle', 'approved', 'consumer_catalogue'),
  ('c6a00000-0000-4000-8000-0000000000a2', 'https://x.invalid/fc-int.jpg', 'lifestyle', 'approved', 'internal_only'),
  ('c6a00000-0000-4000-8000-0000000000a6', 'https://x.invalid/fc-unappr.jpg', 'lifestyle', 'approved', 'consumer_catalogue'),
  ('c6a00000-0000-4000-8000-0000000000a6', 'https://x.invalid/fc-unappr.jpg', 'lifestyle', 'raw', 'internal_only');
set local session_replication_role = origin;

select is((select hero_image_url from public.published_products_v1() where sku = 'FC-PUB'), 'https://x.invalid/fc-pub.jpg', 'consumer_catalogue hero is returned');
select is((select hero_image_url from public.published_products_v1() where sku = 'FC-INT'), null, 'internal_only hero is withheld (NULL)');
select is((select hero_media_audience from public.published_products_v1() where sku = 'FC-INT'), 'internal_only', 'the audience label still tells the consumer why');
select is((select hero_image_url from public.published_products_v1() where sku = 'FC-LEGACY'), 'https://x.invalid/fc-legacy.jpg', 'a legacy hero with no media row is unchanged');
select is((select hero_image_url from public.published_products_v1() where sku = 'FC-SHARED'), null, 'another product reusing an internal_only URL is also withheld');
select is((select hero_image_url from public.published_products_v1() where sku = 'FC-FALLBACK'), null, 'the image_url fallback is withheld as well');
select is((select hero_image_url from public.published_products_v1() where sku = 'FC-UNAPPR'), null, 'an unapproved internal_only duplicate of the URL withholds it (fail closed)');

set local role anon;
select is((select hero_image_url from public.published_products_v1() where sku = 'FC-INT'), null, 'anon never receives the internal_only hero URL');
reset role;

select * from finish();
rollback;
