-- Contract coverage for 20261217170000_product_media_audience_no_status_promotion_v1.
begin;
select plan(7);

select set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
insert into public.products (id, name, category, sku, hsn_code, production_department, is_active)
values ('b5500000-0000-4000-8000-0000000000a1', 'MT Product', 'sweets', 'MT-PROD', '2106', 'fusion_sweets', true)
on conflict (id) do nothing;

insert into public.product_media (id, product_id, file_url, type, status, audience) values
  ('b5500000-0000-4000-8000-000000000001', 'b5500000-0000-4000-8000-0000000000a1', 'https://x.invalid/a.jpg', 'lifestyle', 'raw', 'internal_only'),
  ('b5500000-0000-4000-8000-000000000002', 'b5500000-0000-4000-8000-0000000000a1', 'https://x.invalid/b.jpg', 'lifestyle', 'approved', 'internal_only'),
  ('b5500000-0000-4000-8000-000000000003', 'b5500000-0000-4000-8000-0000000000a1', 'https://x.invalid/c.jpg', 'lifestyle', 'raw', 'consumer_catalogue');

select is((select audience from public.product_media where id = 'b5500000-0000-4000-8000-000000000002'), 'internal_only', 'insert keeps an explicit internal_only audience');

update public.product_media set status = 'approved' where id = 'b5500000-0000-4000-8000-000000000001';
select is((select audience from public.product_media where id = 'b5500000-0000-4000-8000-000000000001'), 'internal_only', 'approving a row does not promote internal_only to consumer_catalogue');

update public.product_media set status = 'approved', angle = 'front' where id = 'b5500000-0000-4000-8000-000000000002';
select is((select audience from public.product_media where id = 'b5500000-0000-4000-8000-000000000002'), 'internal_only', 'updating an approved internal_only row keeps it internal_only');

update public.product_media set status = 'approved' where id = 'b5500000-0000-4000-8000-000000000003';
select is((select audience from public.product_media where id = 'b5500000-0000-4000-8000-000000000003'), 'consumer_catalogue', 'an explicit consumer_catalogue audience is untouched by approval');

update public.product_media set type = 'label_proof' where id = 'b5500000-0000-4000-8000-000000000003';
select is((select audience from public.product_media where id = 'b5500000-0000-4000-8000-000000000003'), 'internal_only', 'proof-like types remain pinned to internal_only');

set local role anon;
select is((select count(*)::int from public.product_media where id in ('b5500000-0000-4000-8000-000000000001', 'b5500000-0000-4000-8000-000000000002')), 0, 'anon cannot read approved internal_only media');
reset role;
select ok(not has_function_privilege('anon', 'public.product_media_default_audience_v1()', 'EXECUTE')
  and not has_function_privilege('authenticated', 'public.product_media_default_audience_v1()', 'EXECUTE'), 'trigger function is not client-callable');

select * from finish();
rollback;
