-- Contract for 20261214074500_ensure_product_media_bucket.sql.
-- All object rows below are synthetic metadata in a disposable test transaction.
begin;

select plan(13);

select is(
  (select count(*)::integer from storage.buckets where id = 'product-media'),
  1, 'canonical product-media bucket exists exactly once'
);
select is(
  (select name from storage.buckets where id = 'product-media'),
  'product-media', 'bucket name matches the canonical public URL path'
);
select is(
  (select public from storage.buckets where id = 'product-media'),
  true, 'approved product-media delivery remains public'
);
select is(
  (select file_size_limit::bigint from storage.buckets where id = 'product-media'),
  52428800::bigint, 'bucket enforces the 50 MiB file limit'
);
select is(
  (select array(select unnest(b.allowed_mime_types) order by 1)
   from storage.buckets b where b.id = 'product-media'),
  array[
    'application/pdf', 'image/avif', 'image/gif', 'image/jpeg',
    'image/png', 'image/webp', 'video/mp4', 'video/webm'
  ]::text[], 'exact eight allowed MIME types, with no duplicate or extra entry'
);
select ok(
  (select relrowsecurity from pg_class where oid = 'storage.objects'::regclass),
  'storage.objects RLS remains enabled'
);
select ok(
  exists(select 1 from pg_policies
    where schemaname = 'storage' and tablename = 'objects'
      and policyname = 'Public read product-media'
      and cmd = 'SELECT' and roles = '{public}'
      and qual like '%product-media%'),
  'existing public-read object policy is retained'
);
select ok(
  exists(select 1 from pg_policies
    where schemaname = 'storage' and tablename = 'objects'
      and policyname = 'Internal staff insert product media'
      and cmd = 'INSERT' and roles = '{authenticated}'
      and with_check like '%product-media%'
      and with_check like '%is_internal_staff%auth.uid()%'),
  'existing insert policy requires internal staff identity'
);
select ok(
  exists(select 1 from pg_policies
    where schemaname = 'storage' and tablename = 'objects'
      and policyname = 'Internal staff update product media'
      and cmd = 'UPDATE' and roles = '{authenticated}'
      and qual like '%product-media%'
      and qual like '%is_internal_staff%auth.uid()%'
      and with_check like '%product-media%'
      and with_check like '%is_internal_staff%auth.uid()%'),
  'existing update policy checks staff authority on old and new rows'
);
select ok(
  exists(select 1 from pg_policies
    where schemaname = 'storage' and tablename = 'objects'
      and policyname = 'Internal staff delete product media'
      and cmd = 'DELETE' and roles = '{authenticated}'
      and qual like '%product-media%'
      and qual like '%is_internal_staff%auth.uid()%'),
  'existing delete policy requires internal staff identity'
);

-- Public visibility is not upload authority. Use no actual file bytes.
insert into storage.objects (id, bucket_id, name)
values ('a1214000-0000-0000-0000-000000000001',
  'product-media', 'products/pgtap-product-media/hero_image/fixture.jpg');

set local role anon;
select is(
  (select count(*)::integer from storage.objects
   where id = 'a1214000-0000-0000-0000-000000000001'),
  1, 'anonymous public reader can read the approved bucket object metadata'
);
select throws_ok(
  $$insert into storage.objects (bucket_id, name)
    values ('product-media', 'products/pgtap-product-media/hero_image/anon.jpg')$$,
  '42501', null, 'anonymous public reader cannot upload'
);
reset role;

set local role authenticated;
set local request.jwt.claim.sub = 'a1214000-0000-0000-0000-000000000099';
set local request.jwt.claim.role = 'authenticated';
select throws_ok(
  $$insert into storage.objects (bucket_id, name)
    values ('product-media', 'products/pgtap-product-media/hero_image/outsider.jpg')$$,
  '42501', null, 'authenticated identity without staff authority cannot upload'
);
reset role;
reset request.jwt.claim.sub;
reset request.jwt.claim.role;

select * from finish();
rollback;
