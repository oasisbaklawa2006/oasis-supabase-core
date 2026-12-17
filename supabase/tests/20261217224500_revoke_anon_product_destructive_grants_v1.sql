-- Contract coverage for 20261217224500_revoke_anon_product_destructive_grants_v1.
begin;
select plan(2);

select ok(
  not has_table_privilege('anon', 'public.products', 'INSERT')
  and not has_table_privilege('anon', 'public.products', 'UPDATE')
  and not has_table_privilege('anon', 'public.products', 'DELETE')
  and not has_table_privilege('anon', 'public.products', 'TRUNCATE'),
  'anon has zero destructive grants on public.products'
);

select ok(
  not has_table_privilege('anon', 'public.product_bom', 'INSERT')
  and not has_table_privilege('anon', 'public.product_bom', 'UPDATE')
  and not has_table_privilege('anon', 'public.product_bom', 'DELETE')
  and not has_table_privilege('anon', 'public.product_bom', 'TRUNCATE'),
  'anon has zero destructive grants on public.product_bom'
);

select * from finish();
rollback;
