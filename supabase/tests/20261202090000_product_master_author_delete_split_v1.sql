-- Contract for 20261202090000_product_master_author_delete_split_v1.sql. Rolls back entirely.
begin;
select plan(16);

insert into public.users (id, role) values
  ('a1202000-0000-0000-0000-000000000001', 'product_manager'),        -- listed
  ('a1202000-0000-0000-0000-000000000002', 'product_manager'),        -- NOT listed
  ('a1202000-0000-0000-0000-000000000003', 'catalogue_contributor'),  -- listed, revoked
  ('a1202000-0000-0000-0000-000000000004', 'sales_executive'),        -- listed but role not allowlisted
  ('a1202000-0000-0000-0000-000000000005', 'catalogue_contributor'),  -- listed, deactivated
  ('a1202000-0000-0000-0000-000000000006', 'admin'),
  ('a1202000-0000-0000-0000-000000000007', 'catalogue_contributor');  -- listed, deleted_at set
update public.users set is_active = false where id = 'a1202000-0000-0000-0000-000000000005';
update public.users set deleted_at = now() where id = 'a1202000-0000-0000-0000-000000000007';

insert into public.product_master_authors (user_id, basis, approved_by) values
  ('a1202000-0000-0000-0000-000000000001', 'test', 'test'),
  ('a1202000-0000-0000-0000-000000000003', 'test', 'test'),
  ('a1202000-0000-0000-0000-000000000004', 'test', 'test'),
  ('a1202000-0000-0000-0000-000000000005', 'test', 'test'),
  ('a1202000-0000-0000-0000-000000000007', 'test', 'test');
update public.product_master_authors set revoked_at = now() where user_id = 'a1202000-0000-0000-0000-000000000003';

select has_function('public', 'can_delete_product_master', array[]::text[], 'can_delete_product_master exists');
select ok(
  not has_function_privilege('anon', 'public.can_delete_product_master()', 'EXECUTE')
  and not has_function_privilege('public', 'public.can_delete_product_master()', 'EXECUTE')
  and has_function_privilege('authenticated', 'public.can_delete_product_master()', 'EXECUTE'),
  'delete authority is authenticated-only');
select is(
  (select count(*)::int from pg_policies
    where schemaname = 'public'
      and (tablename, policyname) in (('product_media','Admins delete product media'),('product_variants','Admins delete product variants'))
      and qual like '%can_delete_product_master()%' and qual not like '%can_write_product_master()%'),
  2, 'media and variant DELETE policies use the delete authority only');
select is((select qual from pg_policies where schemaname='public' and tablename='products' and policyname='Admins delete products'),
  'is_admin()', 'products DELETE stays on is_admin()');
select ok((select qual like '%can_delete_product_master()%' and qual not like '%can_write_product_master()%'
             from pg_policies where schemaname='storage' and tablename='objects' and policyname='studio_staging_delete_reviewer_v1'),
  'staging DELETE policy uses the delete authority');
select is((select count(*)::int from public.product_master_authors where user_id::text not like 'a1202000-%'), 0,
  'migration lists nobody (no production author rows in a clean database)');

set local role authenticated;
set local request.jwt.claim.role = 'authenticated';

set local request.jwt.claim.sub = 'a1202000-0000-0000-0000-000000000001';
select ok(public.can_write_product_master(), 'listed product_manager can create/edit');
select ok(not public.can_delete_product_master(), 'listed product_manager cannot delete');

set local request.jwt.claim.sub = 'a1202000-0000-0000-0000-000000000002';
select ok(not public.can_write_product_master(), 'unlisted product_manager cannot write (role alone grants nothing)');

set local request.jwt.claim.sub = 'a1202000-0000-0000-0000-000000000003';
select ok(not public.can_write_product_master(), 'revoked author cannot write');

set local request.jwt.claim.sub = 'a1202000-0000-0000-0000-000000000004';
select ok(not public.can_write_product_master(), 'listed but non-allowlisted role cannot write');

set local request.jwt.claim.sub = 'a1202000-0000-0000-0000-000000000005';
select ok(not public.can_write_product_master(), 'deactivated author cannot write');

set local request.jwt.claim.sub = 'a1202000-0000-0000-0000-000000000007';
select ok(not public.can_write_product_master(), 'soft-deleted author cannot write');

set local request.jwt.claim.sub = 'a1202000-0000-0000-0000-000000000006';
select ok(public.can_write_product_master() and public.can_delete_product_master(), 'active admin keeps write and delete');

-- is_internal_staff alone is still not write authority
set local request.jwt.claim.sub = 'a1202000-0000-0000-0000-000000000004';
select ok(not public.can_write_product_master() and not public.can_delete_product_master(),
  'non-author staff role has neither write nor delete');

reset role;
select ok(
  (select count(*)::int from pg_proc p where p.pronamespace = 'public'::regnamespace
     and p.proname = 'can_write_product_master' and p.prosecdef and p.proconfig @> array['search_path=""']) = 1,
  'can_write_product_master stays SECURITY DEFINER with empty search_path');
select * from finish();
rollback;
