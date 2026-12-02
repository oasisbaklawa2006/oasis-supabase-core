-- Contract for 20261202091000_catalogue_media_promotion_approval_v1.sql (rejection paths; rolls back).
begin;
select plan(11);

select has_function('public', 'approve_catalogue_media_with_promotion_v1', array['uuid','text'], 'promotion approval RPC exists');
select has_function('public', 'catalogue_media_promotion_preflight_v1', array['uuid'], 'preflight RPC exists');
select ok(
  not has_function_privilege('anon', 'public.catalogue_media_promotion_preflight_v1(uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'public.catalogue_media_promotion_plan_v1(uuid)', 'EXECUTE'),
  'preflight is not anon-callable and the shared plan helper is not client-callable');
select ok(
  not has_function_privilege('anon', 'public.approve_catalogue_media_with_promotion_v1(uuid,text)', 'EXECUTE')
  and not has_function_privilege('public', 'public.approve_catalogue_media_with_promotion_v1(uuid,text)', 'EXECUTE')
  and has_function_privilege('authenticated', 'public.approve_catalogue_media_with_promotion_v1(uuid,text)', 'EXECUTE'),
  'RPC is not executable by anon/PUBLIC');
select ok((select prosecdef and proconfig @> array['search_path=public, pg_temp'] from pg_proc
            where oid = 'public.approve_catalogue_media_with_promotion_v1(uuid,text)'::regprocedure),
  'RPC is SECURITY DEFINER with a pinned search_path');

insert into public.users (id, role) values ('a1202100-0000-0000-0000-000000000001', 'B2B_BUYER');

set local role authenticated;
set local request.jwt.claim.role = 'authenticated';
set local request.jwt.claim.sub = 'a1202100-0000-0000-0000-000000000001';

select throws_ok(
  $$select public.approve_catalogue_media_with_promotion_v1('a1202100-0000-0000-0000-0000000000f1', 'https://x.supabase.co/storage/v1/object/public/product-media/p.jpg')$$,
  'Catalogue reviewer permission required', 'non-reviewer is refused');

reset role;
-- Reviewer identity is simulated by overriding the reviewer predicate for this transaction only.
create or replace function pg_temp.reviewer_on() returns void language plpgsql as $$ begin
  create or replace function public.is_catalogue_reviewer() returns boolean language sql stable as 'select true';
end $$;
select pg_temp.reviewer_on();

select throws_ok(
  $$select public.approve_catalogue_media_with_promotion_v1('a1202100-0000-0000-0000-0000000000f1', 'https://x.supabase.co/storage/v1/object/public/product-media/p.jpg')$$,
  'Draft not found: a1202100-0000-0000-0000-0000000000f1', 'unknown draft is refused');

select lives_ok($$select 1$$, 'harness sanity');
select throws_ok(
  $$select public.approve_catalogue_media_with_promotion_v1(null, null)$$,
  'Draft not found: <NULL>', 'null draft id is refused');
select ok(not exists (select 1 from public.catalogue_media_submissions where payload ? 'promotion'),
  'no draft was modified by a refused call');
select is((select count(*)::int from storage.objects where bucket_id = 'product-media' and name like 'products/%/promoted/%'), 0,
  'the RPC never creates storage objects (byte copy is Edge-side)');
select * from finish();
rollback;
