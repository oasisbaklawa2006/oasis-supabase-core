begin;
-- Contract coverage for 20270102090000_studio_media_library_v1.sql
-- Synthetic rows only; everything rolls back.
select plan(18);

select is((select public from storage.buckets where id = 'media-library'), false, 'library bucket is private');
select is(
  (select classification from public.storage_bucket_contracts where bucket_id = 'media-library'),
  'private_internal', 'library bucket is registered as private');
select ok(
  not has_table_privilege('anon', 'public.media_library_assets', 'select')
  and not has_table_privilege('anon', 'public.media_library_folders', 'select')
  and not has_table_privilege('anon', 'public.media_library_uses', 'select'),
  'anon holds no library privileges');
select ok(
  not has_column_privilege('authenticated', 'public.media_library_assets', 'file_path', 'update')
  and not has_table_privilege('authenticated', 'public.media_library_assets', 'delete'),
  'files cannot be repointed or records deleted by staff');

set local session_replication_role = replica;
insert into auth.users (id, email) values
 ('51000000-0000-0000-0000-000000000001','library-owner@example.invalid'),
 ('51000000-0000-0000-0000-000000000002','library-contributor@example.invalid'),
 ('51000000-0000-0000-0000-000000000003','library-sales@example.invalid');
insert into public.users (id, role, is_active) values
 ('51000000-0000-0000-0000-000000000001','super_admin',true),
 ('51000000-0000-0000-0000-000000000002','catalogue_contributor',true),
 ('51000000-0000-0000-0000-000000000003','sales',true);
insert into public.roles (id, role_key, role_name, is_active) values
 ('51000000-0000-0000-0000-00000000a001','super_admin','Super Admin',true),
 ('51000000-0000-0000-0000-00000000a002','catalogue_contributor','Catalogue Contributor',true),
 ('51000000-0000-0000-0000-00000000a003','sales','Sales',true)
 on conflict(role_key) do update set is_active=true;
insert into public.user_role_map(user_id,role_id)
 select f.user_id, r.id
 from (values
   ('51000000-0000-0000-0000-000000000001'::uuid,'super_admin'),
   ('51000000-0000-0000-0000-000000000002'::uuid,'catalogue_contributor'),
   ('51000000-0000-0000-0000-000000000003'::uuid,'sales')) f(user_id,role_key)
 join public.roles r on r.role_key=f.role_key
 on conflict(user_id,role_id) do nothing;
insert into public.permissions(permission_key,module_name,permission_name)
values ('catalogue.media.submit','catalogue','Submit catalogue media')
on conflict (permission_key) do nothing;
insert into public.role_permission_map(role_id,permission_id)
select r.id,p.id from public.roles r
join public.permissions p on p.permission_key='catalogue.media.submit'
where r.role_key='catalogue_contributor'
on conflict do nothing;
set local session_replication_role = origin;

-- The owner uploads.
set local role authenticated;
select set_config('request.jwt.claims','{"sub":"51000000-0000-0000-0000-000000000001","role":"authenticated"}',true);
select set_config('request.jwt.claim.sub','51000000-0000-0000-0000-000000000001',true);

select lives_ok($$
  insert into storage.objects(bucket_id,name,owner_id) values
   ('media-library','library/51000000-0000-0000-0000-0000000000aa/original.jpg','51000000-0000-0000-0000-000000000001'),
   ('media-library','library/51000000-0000-0000-0000-0000000000aa/file.webp','51000000-0000-0000-0000-000000000001')
$$, 'owner can store a photo with no product');
select throws_ok($$
  insert into storage.objects(bucket_id,name,owner_id)
  values('media-library','products/x/submissions/a.jpg','51000000-0000-0000-0000-000000000001')
$$, '42501', null, 'only the library layout is accepted');
select lives_ok($$
  insert into public.media_library_folders(name) values ('Gift boxes')
$$, 'folder can be created');
select lives_ok($$
  insert into public.media_library_assets
    (id,title,original_path,file_path,mime_type,width,height,bytes,original_bytes,content_sha256)
  values ('51000000-0000-0000-0000-0000000000aa','Tray',
    'library/51000000-0000-0000-0000-0000000000aa/original.jpg',
    'library/51000000-0000-0000-0000-0000000000aa/file.webp',
    'image/webp',800,800,1000,5000,repeat('a',64))
$$, 'library record is created without a product');
select throws_ok($$
  insert into public.media_library_assets
    (id,title,original_path,file_path,mime_type,bytes,original_bytes,content_sha256)
  values ('51000000-0000-0000-0000-0000000000bb','Borrowed',
    'library/51000000-0000-0000-0000-0000000000aa/original.jpg',
    'library/51000000-0000-0000-0000-0000000000aa/file.webp',
    'image/webp',1,1,repeat('b',64))
$$, '23514', null, 'a record cannot point at another record''s files');

-- A contributor shares the library but cannot remove someone else's photo.
select set_config('request.jwt.claims','{"sub":"51000000-0000-0000-0000-000000000002","role":"authenticated"}',true);
select set_config('request.jwt.claim.sub','51000000-0000-0000-0000-000000000002',true);
select is((select count(*)::int from public.media_library_assets), 1, 'contributor sees the shared library');
select lives_ok($$
  update public.media_library_assets set labels = '{eid}'
   where id = '51000000-0000-0000-0000-0000000000aa'
$$, 'contributor can label');
select throws_ok($$
  update public.media_library_assets set archived_at = now()
   where id = '51000000-0000-0000-0000-0000000000aa'
$$, '42501', 'Only the uploader or a reviewer can remove this photo', 'contributor cannot archive another''s photo');
select throws_ok($$
  insert into public.media_library_assets
    (id,title,original_path,file_path,mime_type,bytes,original_bytes,content_sha256,created_by)
  values ('51000000-0000-0000-0000-0000000000cc','Forged',
    'library/51000000-0000-0000-0000-0000000000cc/original.jpg',
    'library/51000000-0000-0000-0000-0000000000cc/file.webp',
    'image/webp',1,1,repeat('c',64),'51000000-0000-0000-0000-000000000001')
$$, '42501', null, 'uploader name cannot be forged');

select lives_ok($$
  insert into public.media_library_uses(asset_id,product_id,media_type)
  select '51000000-0000-0000-0000-0000000000aa', id, 'hero_image' from public.products limit 0
$$, 'an attachment can be recorded by catalogue staff');

-- Staff without catalogue media authority see and store nothing.
select set_config('request.jwt.claims','{"sub":"51000000-0000-0000-0000-000000000003","role":"authenticated"}',true);
select set_config('request.jwt.claim.sub','51000000-0000-0000-0000-000000000003',true);
select is((select count(*)::int from public.media_library_assets), 0, 'sales sees no library records');
select is(
  (select count(*)::int from storage.objects where bucket_id = 'media-library'), 0,
  'sales sees no library files');
select throws_ok($$
  insert into storage.objects(bucket_id,name,owner_id)
  values('media-library','library/51000000-0000-0000-0000-0000000000dd/file.webp','51000000-0000-0000-0000-000000000003')
$$, '42501', null, 'sales cannot upload');
select throws_ok($$
  insert into public.media_library_folders(name) values ('Sales folder')
$$, '42501', null, 'sales cannot create folders');
reset role;

select * from finish();
rollback;
