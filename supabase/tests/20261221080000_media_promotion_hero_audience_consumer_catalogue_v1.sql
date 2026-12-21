-- Contract coverage for 20261221080000_media_promotion_hero_audience_consumer_catalogue_v1.
-- Behavioural proof that a governed promoted hero row becomes consumer_catalogue lives in
-- 20261202091000_catalogue_media_promotion_approval_v1.sql (assertion added in the same PR).
begin;
select plan(8);

select ok(pg_get_functiondef('public.enforce_catalogue_media_publication_hold_v1()'::regprocedure) like '%SET audience = ''consumer_catalogue''%',
  'the publication-hold trigger marks the proven promoted hero consumer_catalogue');
select ok(pg_get_functiondef('public.approve_catalogue_media_submission(uuid)'::regprocedure) like '%SET audience = ''consumer_catalogue''%',
  'the approval RPC marks a reviewer-promoted proven hero consumer_catalogue');
select ok((select p.prosecdef and p.proconfig @> array['search_path=public, pg_temp'] from pg_proc p where p.oid = 'public.approve_catalogue_media_submission(uuid)'::regprocedure),
  'approval RPC stays SECURITY DEFINER with its pinned search_path');
select ok((select p.prosecdef and p.proconfig @> array['search_path=public, pg_temp'] from pg_proc p where p.oid = 'public.enforce_catalogue_media_publication_hold_v1()'::regprocedure),
  'publication-hold trigger function stays SECURITY DEFINER with its pinned search_path');
select ok(has_function_privilege('authenticated', 'public.approve_catalogue_media_submission(uuid)', 'EXECUTE')
  and has_function_privilege('service_role', 'public.approve_catalogue_media_submission(uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.approve_catalogue_media_submission(uuid)', 'EXECUTE')
  and not has_function_privilege('public', 'public.approve_catalogue_media_submission(uuid)', 'EXECUTE'),
  'approval RPC grants unchanged');
select ok(not has_function_privilege('authenticated', 'public.enforce_catalogue_media_publication_hold_v1()', 'EXECUTE')
  and not has_function_privilege('anon', 'public.enforce_catalogue_media_publication_hold_v1()', 'EXECUTE')
  and not has_function_privilege('public', 'public.enforce_catalogue_media_publication_hold_v1()', 'EXECUTE'),
  'trigger function stays non-executable by client roles');
select ok(exists (select 1 from pg_trigger t where t.tgname = 'catalogue_media_publication_hold_v1' and not t.tgisinternal and t.tgenabled <> 'D'),
  'the publication-hold trigger is still installed and enabled');

-- Status-only approval must still never promote internal_only media (20261217170000 rule preserved).
select set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
set local session_replication_role = replica;
insert into public.products (id, name, category, sku, hsn_code, production_department, is_active, visible_in_catalog, is_catalogue_ready) values
  ('c6b00000-0000-4000-8000-0000000000a1', 'HA Fixture', 'sweets', 'HA-FIX', '2106', 'fusion_sweets', true, true, true);
insert into public.product_media (id, product_id, file_url, type, status, audience) values
  ('c6b00000-0000-4000-8000-0000000000b1', 'c6b00000-0000-4000-8000-0000000000a1', 'https://x.invalid/ha-raw.jpg', 'lifestyle', 'raw', 'internal_only');
set local session_replication_role = origin;
update public.product_media set status = 'approved' where id = 'c6b00000-0000-4000-8000-0000000000b1';
select is((select audience from public.product_media where id = 'c6b00000-0000-4000-8000-0000000000b1'), 'internal_only',
  'status-only approval does not promote internal_only media');

select * from finish();
rollback;
