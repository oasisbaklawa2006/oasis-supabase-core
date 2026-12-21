-- Storage SELECT audit for customer document buckets (Task 07a producer).
-- Ensures buyer reads stay behind customer_document_object_readable_v1 with no
-- permissive authenticated OR bypass on final-invoices / proforma-invoices paths.
begin;
select plan(6);

select ok(
  exists (
    select 1 from pg_policies
    where schemaname = 'storage' and tablename = 'objects'
      and policyname = 'customer_document_read_owner_v1'
      and cmd = 'SELECT' and roles::text = '{authenticated}'
  ),
  'customer_document_read_owner_v1 SELECT policy exists for authenticated'
);

select ok(
  (select qual from pg_policies
   where schemaname = 'storage' and tablename = 'objects'
     and policyname = 'customer_document_read_owner_v1' limit 1)
  like '%customer_document_object_readable_v1(bucket_id, name)%'
  and (select qual from pg_policies
   where schemaname = 'storage' and tablename = 'objects'
     and policyname = 'customer_document_read_owner_v1' limit 1)
  not ilike '% or %',
  'customer read policy delegates only to the definer predicate (no OR bypass)'
);

select is(
  (select count(*)::int from pg_policies
   where schemaname = 'storage' and tablename = 'objects' and cmd = 'SELECT'
     and roles::text like '%authenticated%'
     and coalesce(qual, '') ilike '%final-invoices%'
     and coalesce(qual, '') not ilike '%customer_document_object_readable_v1%'),
  0,
  'no authenticated storage SELECT policy names final-invoices outside the customer predicate'
);

select is(
  (select count(*)::int from pg_policies
   where schemaname = 'storage' and tablename = 'objects' and cmd = 'SELECT'
     and roles::text like '%authenticated%'
     and coalesce(qual, '') ilike '%proforma-invoices%'
     and coalesce(qual, '') not ilike '%customer_document_object_readable_v1%'),
  0,
  'no authenticated storage SELECT policy names proforma-invoices outside the customer predicate'
);

select ok(
  pg_get_functiondef('public.customer_document_object_readable_v1(text,text)'::regprocedure)
    like '%customer_document_download_grant_url_v1%',
  'storage predicate re-checks issued grant (voided documents fail closed)'
);

select ok(
  pg_get_functiondef('public.customer_document_download_grant_url_v1(uuid,text,uuid)'::regprocedure)
    like '%f.status = ''ISSUED''%'
    and pg_get_functiondef('public.customer_document_download_grant_url_v1(uuid,text,uuid)'::regprocedure)
    like '%p.status = ''ISSUED''%',
  'grant helper requires ISSUED final and proforma invoices'
);

select * from finish();
rollback;