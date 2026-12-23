-- Contract for migration 20261223150000: admins of either role casing can save
-- product tags; deactivated admins, other staff and buyers cannot.
begin;

select plan(12);

insert into auth.users (id, email)
select ('c0300000-0000-4000-8000-00000000000' || n)::uuid, 'tagmap-' || n || '@example.invalid'
from generate_series(1, 6) n;

insert into public.users (id, email, role, is_active, deleted_at)
select ('c0300000-0000-4000-8000-00000000000' || n)::uuid, 'tagmap-' || n || '@example.invalid', r, a, null
from (values
  (1, 'SUPER_ADMIN', true),
  (2, 'super_admin', true),
  (3, 'ADMIN', true),
  (4, 'admin', false),
  (5, 'production_manager', true),
  (6, 'b2b_buyer', true)
) v(n, r, a);

insert into public.products (id, name, sku, category, hsn_code) values
  ('c0300000-0000-4000-8000-0000000000a1', 'Tag casing fixture', 'TAG-CASING-1', 'Ready packs', '19059090');
insert into public.product_tags (id, tag_key, tag_label) values
  ('c0300000-0000-4000-8000-0000000000b1', 'tag_casing_1', 'One'),
  ('c0300000-0000-4000-8000-0000000000b2', 'tag_casing_2', 'Two');
insert into public.product_tag_mapping (product_id, tag_id, manual_sort_index) values
  ('c0300000-0000-4000-8000-0000000000a1', 'c0300000-0000-4000-8000-0000000000b1', 7);

create function pg_temp.act_as(n int) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object(
    'sub', 'c0300000-0000-4000-8000-00000000000' || n, 'role', 'authenticated')::text, true);
  select set_config('request.jwt.claim.sub', 'c0300000-0000-4000-8000-00000000000' || n, true);
$$;
create function pg_temp.affected(q text) returns int language plpgsql as $$
declare c int; begin execute q; get diagnostics c = row_count; return c; end $$;
create function pg_temp.add_tag() returns int language sql as $$
  select pg_temp.affected($q$ insert into public.product_tag_mapping (product_id, tag_id)
    values ('c0300000-0000-4000-8000-0000000000a1', 'c0300000-0000-4000-8000-0000000000b2') $q$) $$;
create function pg_temp.remove_tag() returns int language sql as $$
  select pg_temp.affected($q$ delete from public.product_tag_mapping
    where product_id = 'c0300000-0000-4000-8000-0000000000a1'
      and tag_id = 'c0300000-0000-4000-8000-0000000000b2' $q$) $$;
grant execute on function pg_temp.act_as(int), pg_temp.affected(text), pg_temp.add_tag(), pg_temp.remove_tag()
  to authenticated;

select is(
  (select array_agg(policyname::text order by policyname) from pg_policies
   where schemaname = 'public' and tablename = 'product_tag_mapping' and cmd = 'ALL'),
  array['Admins manage product_tag_mapping'],
  'one write policy remains on product_tag_mapping');

set local role authenticated;

select pg_temp.act_as(1);
select is(pg_temp.add_tag(), 1, 'SUPER_ADMIN can add a product tag');
select is(pg_temp.remove_tag(), 1, 'SUPER_ADMIN can remove a product tag');
select pg_temp.act_as(2);
select is(pg_temp.add_tag(), 1, 'super_admin can add a product tag');
select is(pg_temp.remove_tag(), 1, 'super_admin can remove a product tag');
select pg_temp.act_as(3);
select is(pg_temp.add_tag(), 1, 'ADMIN can add a product tag');
select is(pg_temp.remove_tag(), 1, 'ADMIN can remove a product tag');

select pg_temp.act_as(4);
select throws_ok($$ select pg_temp.add_tag() $$, '42501', null, 'deactivated admin cannot add a product tag');
select pg_temp.act_as(5);
select throws_ok($$ select pg_temp.add_tag() $$, '42501', null, 'non-admin staff cannot add a product tag');
select is(pg_temp.affected($$ delete from public.product_tag_mapping
  where product_id = 'c0300000-0000-4000-8000-0000000000a1' $$), 0, 'non-admin staff cannot remove product tags');
select pg_temp.act_as(6);
select throws_ok($$ select pg_temp.add_tag() $$, '42501', null, 'buyer cannot add a product tag');

reset role;
select is(
  (select manual_sort_index from public.product_tag_mapping
   where product_id = 'c0300000-0000-4000-8000-0000000000a1'
     and tag_id = 'c0300000-0000-4000-8000-0000000000b1'),
  7, 'existing mapping and its sort order are untouched');

select * from finish();
rollback;
