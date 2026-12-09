-- Contract coverage for 20261209120000_governed_product_alias.
begin;
select plan(10);
select has_function('public', 'upsert_product_alias_governed', array['uuid','text'], 'governed alias writer exists');
select ok(not has_function_privilege('anon','public.upsert_product_alias_governed(uuid,text)','EXECUTE'), 'anon cannot call alias writer');
select ok(not has_table_privilege('authenticated','public.product_alias_write_audit','INSERT'), 'client cannot forge audit records');
insert into public.users (id, role) values
  ('11500000-0000-4000-8000-000000000001', 'ADMIN'),
  ('11500000-0000-4000-8000-000000000002', 'PROD_FUSION');
insert into public.products (id, name, category, sku, hsn_code, production_department, is_active) values
  ('11500000-0000-4000-8000-000000000011','Alias Product A','sweets','TEST-ALIAS-A','2106','fusion_sweets',true),
  ('11500000-0000-4000-8000-000000000012','Alias Product B','sweets','TEST-ALIAS-B','2106','fusion_sweets',true);
set local request.jwt.claim.sub = '11500000-0000-4000-8000-000000000002';
select throws_ok($$select public.upsert_product_alias_governed('11500000-0000-4000-8000-000000000011','Core Governed Alias')$$,
  '42501', 'ALIAS_WRITE_FORBIDDEN', 'production role denied');
set local request.jwt.claim.sub = '11500000-0000-4000-8000-000000000001';
select is((public.upsert_product_alias_governed('11500000-0000-4000-8000-000000000011', ' Core  Governed Alias ')).alias_text,
  'Core Governed Alias', 'alias spacing normalized');
select throws_ok($$select public.upsert_product_alias_governed('11500000-0000-4000-8000-000000000012','core governed alias')$$,
  '23505', 'PRODUCT_ALIAS_COLLISION', 'alias cannot move across products');
select is((select count(*) from public.product_alias_write_audit where actor_id = '11500000-0000-4000-8000-000000000001'),
  1::bigint, 'committed mutation audited once');
select is((select r.product_id from public.whatsapp_resolve_governed_product_line(
  '{"product_name":"Core Governed Alias"}'::jsonb) r),
  '11500000-0000-4000-8000-000000000011'::uuid, 'single-space alias resolves');
select is((select r.product_id from public.whatsapp_resolve_governed_product_line(
  '{"product_name":"Core  Governed Alias"}'::jsonb) r),
  '11500000-0000-4000-8000-000000000011'::uuid, 'repeated-space alias resolves');
-- Legacy conflicting spellings must remain ambiguous, never select one product.
insert into public.product_aliases (alias_text, canonical_name, product_id)
values ('Core  Governed Alias', 'Alias Product B', '11500000-0000-4000-8000-000000000012');
select is((select r.resolution_status from public.whatsapp_resolve_governed_product_line(
  '{"product_name":"Core Governed Alias"}'::jsonb) r), 'AMBIGUOUS', 'normalized cross-product aliases fail closed');
select * from finish();
rollback;
