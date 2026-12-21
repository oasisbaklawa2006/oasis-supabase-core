-- pgTAP V1: Core #484 internal_only metadata repoint (no public product-media URLs on the 3 rows).
begin;
select plan(10);

select col_is_null(
  'public', 'product_media', 'file_url',
  'migration 20261221200000 allows null file_url for orphan quarantine on clean replay'
);

select set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);

insert into public.product_media (
  id, product_id, file_url, type, status, audience
) values
  (
    '2fa974dd-0aa5-4f78-b78a-8fd67626de16',
    null,
    'https://tcxvcatsqqertcnycuop.supabase.co/storage/v1/object/public/product-media/products/unassigned/raw/1781471592108-few_baklawa.png',
    'hero_image',
    'raw',
    'internal_only'
  ),
  (
    '63076479-d385-4c9c-8388-d5ddfbe9b8d2',
    null,
    'https://tcxvcatsqqertcnycuop.supabase.co/storage/v1/object/public/product-media/products/unassigned/raw/1794978474619-image.jpg',
    'hero_image',
    'raw',
    'internal_only'
  ),
  (
    '13551378-3ac9-4a3d-8f43-95dbc29f8c1d',
    null,
    'https://tcxvcatsqqertcnycuop.supabase.co/storage/v1/object/public/product-media/products/unassigned/raw/1794976139392-image.jpg',
    'raw_photo',
    'raw',
    'internal_only'
  )
on conflict (id) do update set
  product_id = excluded.product_id,
  file_url = excluded.file_url,
  type = excluded.type,
  status = excluded.status,
  audience = excluded.audience;

select lives_ok(
  $$select public.remediate_product_media_484_internal_staging_repoint_v1()$$,
  'remediation function runs on production fingerprint fixtures'
);

select is(
  (select file_url from public.product_media where id = '2fa974dd-0aa5-4f78-b78a-8fd67626de16'),
  'https://tcxvcatsqqertcnycuop.supabase.co/storage/v1/object/authenticated/product-media-staging/internal/unassigned/1781471592108-few_baklawa.png',
  'few_baklawa repointed to staging authenticated URL'
);

select is(
  (select file_url from public.product_media where id = '63076479-d385-4c9c-8388-d5ddfbe9b8d2'),
  'https://tcxvcatsqqertcnycuop.supabase.co/storage/v1/object/authenticated/product-media-staging/internal/unassigned/1794978474619-image.jpg',
  'verified jpg repointed to staging authenticated URL'
);

select ok(
  (select file_url is null from public.product_media where id = '13551378-3ac9-4a3d-8f43-95dbc29f8c1d'),
  'orphan row quarantined with null file_url'
);

select is(
  (select count(*)::bigint from public.product_media
    where id in (
      '2fa974dd-0aa5-4f78-b78a-8fd67626de16',
      '63076479-d385-4c9c-8388-d5ddfbe9b8d2',
      '13551378-3ac9-4a3d-8f43-95dbc29f8c1d'
    )
    and file_url like '%/storage/v1/object/public/product-media%'),
  0::bigint,
  'none of the 3 IDs retain public product-media URLs'
);

select is(
  (select count(*)::bigint from public.product_media
    where audience <> 'consumer_catalogue'
      and file_url like '%/storage/v1/object/public/%'),
  0::bigint,
  'no non-catalogue row references any public bucket URL after remediation'
);

select is(
  (select audience from public.product_media where id = '2fa974dd-0aa5-4f78-b78a-8fd67626de16'),
  'internal_only',
  'audience unchanged on repointed row'
);

set local role anon;
select is(
  (select count(*)::int from public.product_media
    where id in (
      '2fa974dd-0aa5-4f78-b78a-8fd67626de16',
      '63076479-d385-4c9c-8388-d5ddfbe9b8d2',
      '13551378-3ac9-4a3d-8f43-95dbc29f8c1d'
    )),
  0,
  'anon still cannot read the three internal_only rows'
);
reset role;

select lives_ok(
  $$select public.remediate_product_media_484_internal_staging_repoint_v1()$$,
  'remediation is idempotent after repoint and quarantine'
);

select * from finish();
rollback;