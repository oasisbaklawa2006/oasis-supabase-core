-- Provision the canonical public delivery bucket on migration-built databases.
-- 20260809210000 only updates an existing row; seed.sql is not a release migration.
-- Preserve the Point 22 internal-staff write and public-read storage policies.
-- Do not convert an unexpected private/colliding bucket or touch stored objects.

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'product-media',
  'product-media',
  true,
  52428800,
  array[
    'image/jpeg', 'image/png', 'image/webp', 'image/gif', 'image/avif',
    'video/mp4', 'video/webm', 'application/pdf'
  ]::text[]
)
on conflict (id) do nothing;

-- The existing public bucket should already conform to the historical limits.
-- Validate parity before any seed runs; reject unexpected configurations rather
-- than weakening a privacy boundary. Array ordering is not a Storage constraint.
do $guard$
begin
  if not exists (
    select 1
    from storage.buckets
    where id = 'product-media'
      and name = 'product-media'
      and public is true
      and file_size_limit = 52428800
      and cardinality(allowed_mime_types) = 8
      and allowed_mime_types @> array[
        'image/jpeg', 'image/png', 'image/webp', 'image/gif', 'image/avif',
        'video/mp4', 'video/webm', 'application/pdf'
      ]::text[]
  ) then
    raise exception 'product-media bucket does not match canonical public delivery and upload limits';
  end if;
end;
$guard$;
