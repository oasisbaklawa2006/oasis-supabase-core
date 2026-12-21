-- Contracts: 20261202091000_catalogue_media_promotion_approval_v1.sql and
-- 20261209170000_gate4_trace_and_media_authority.sql (disposable fixtures; rolls back).
begin;
select plan(64);

select is(
  array(select privilege from unnest(array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) privilege
    where has_table_privilege('service_role','public.ols_central_scan_submissions',privilege) order by privilege),
  array['INSERT','SELECT','UPDATE'], 'Trace ledger service access is limited to select, insert and update');
select is(
  array(select privilege from unnest(array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) privilege
    where has_table_privilege('service_role','public.catalogue_media_promotion_claims_v1',privilege) order by privilege),
  array['SELECT'], 'promotion claims are read-only for the service role outside protected RPCs');
select ok(
  has_function_privilege('service_role','public.catalogue_media_promotion_copy_confirmed_v1(uuid,uuid)','EXECUTE')
  and not has_function_privilege('authenticated','public.approve_catalogue_draft_internal(text,uuid)','EXECUTE'),
  'the service can confirm copies while authenticated reviewers use the named approval RPCs');

select has_function('public', 'approve_catalogue_media_with_promotion_v1', array['uuid','text','uuid'], 'promotion approval RPC exists (claim-gated, 3 args)');
select has_function('public', 'catalogue_media_promotion_preflight_v1', array['uuid'], 'preflight RPC exists');
select ok(
  not has_function_privilege('anon', 'public.catalogue_media_promotion_preflight_v1(uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'public.catalogue_media_promotion_plan_v1(uuid)', 'EXECUTE'),
  'preflight is not anon-callable and the shared plan helper is not client-callable');
select ok(
  not has_function_privilege('anon', 'public.approve_catalogue_media_with_promotion_v1(uuid,text,uuid)', 'EXECUTE')
  and not has_function_privilege('public', 'public.approve_catalogue_media_with_promotion_v1(uuid,text,uuid)', 'EXECUTE')
  and has_function_privilege('authenticated', 'public.approve_catalogue_media_with_promotion_v1(uuid,text,uuid)', 'EXECUTE'),
  'RPC is not executable by anon/PUBLIC');
select ok((select prosecdef and proconfig @> array['search_path=public, pg_temp'] from pg_proc
            where oid = 'public.approve_catalogue_media_with_promotion_v1(uuid,text,uuid)'::regprocedure),
  'RPC is SECURITY DEFINER with a pinned search_path');

insert into public.users (id, role) values ('a1202100-0000-0000-0000-000000000001', 'B2B_BUYER');

set local role authenticated;
set local request.jwt.claim.role = 'authenticated';
set local request.jwt.claim.sub = 'a1202100-0000-0000-0000-000000000001';

select throws_ok(
  $$select public.approve_catalogue_media_with_promotion_v1('a1202100-0000-0000-0000-0000000000f1', 'https://x.supabase.co/storage/v1/object/public/product-media/p.jpg', gen_random_uuid())$$,
  'Catalogue reviewer permission required', 'non-reviewer is refused');

reset role;
-- Reviewer identity is simulated by overriding the reviewer predicate for this transaction only.
create or replace function pg_temp.reviewer_on() returns void language plpgsql as $$ begin
  create or replace function public.is_catalogue_reviewer() returns boolean language sql stable as 'select true';
end $$;
select pg_temp.reviewer_on();

select throws_ok(
  $$select public.approve_catalogue_media_with_promotion_v1('a1202100-0000-0000-0000-0000000000f1', 'https://x.supabase.co/storage/v1/object/public/product-media/p.jpg', gen_random_uuid())$$,
  'Draft not found: a1202100-0000-0000-0000-0000000000f1', 'unknown draft is refused');

select lives_ok($$select 1$$, 'harness sanity');
select throws_ok(
  $$select public.approve_catalogue_media_with_promotion_v1(null, null, null)$$,
  'Draft not found: <NULL>', 'null draft id is refused');
select ok(not exists (select 1 from public.catalogue_media_submissions where payload ? 'promotion'),
  'no draft was modified by a refused call');
select is((select count(*)::int from storage.objects where bucket_id = 'product-media' and name like 'products/%/promoted/%'), 0,
  'the RPC never creates storage objects (byte copy is Edge-side)');
select has_function('public', 'catalogue_media_promotion_claim_v1', array['uuid','uuid'], 'claim RPC exists');
select has_function('public', 'catalogue_media_promotion_release_v1', array['uuid','uuid'], 'release RPC exists');
select ok(
  not has_function_privilege('anon', 'public.catalogue_media_promotion_claim_v1(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.catalogue_media_promotion_release_v1(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.catalogue_media_promotion_cleanup_done_v1(uuid,uuid)', 'EXECUTE'),
  'claim, release and cleanup-done RPCs are not anon-callable');
select ok(
  (select relrowsecurity from pg_class where oid = 'public.catalogue_media_promotion_claims_v1'::regclass)
  and not has_table_privilege('authenticated', 'public.catalogue_media_promotion_claims_v1', 'SELECT')
  and not has_table_privilege('anon', 'public.catalogue_media_promotion_claims_v1', 'INSERT')
  and (select count(*) from pg_policies where tablename = 'catalogue_media_promotion_claims_v1') = 0,
  'claims table has RLS, no client privileges and no client policies');
select is(
  public.catalogue_media_promotion_attempt_path_v1(
    'products/p/promoted/d.jpg', 'a1202100-0000-0000-0000-000000000011'::uuid),
  'products/p/promoted/d/a1202100-0000-0000-0000-000000000011.jpg',
  'claim A has its own object key');
select isnt(
  public.catalogue_media_promotion_attempt_path_v1(
    'products/p/promoted/d.jpg', 'a1202100-0000-0000-0000-000000000011'::uuid),
  public.catalogue_media_promotion_attempt_path_v1(
    'products/p/promoted/d.jpg', 'a1202100-0000-0000-0000-000000000012'::uuid),
  'delayed cleanup for claim A cannot target successor B');
select ok(
  not has_function_privilege('authenticated', 'public.catalogue_media_promotion_attempt_path_v1(text,uuid)', 'EXECUTE'),
  'internal attempt path function is not client-callable');
-- Disposable database fixture: simulate Storage metadata, not a real byte-copy.
-- Exercise actual claim/release/approve RPCs and stale-token fencing. Real late Storage API deletion is an isolated integration gate.
SET LOCAL session_replication_role = replica;
INSERT INTO auth.users (id, email) VALUES
 ('a1202100-0000-0000-0000-000000000021', 'media-claim-reviewer@test.invalid');
INSERT INTO public.users (id, role) VALUES
 ('a1202100-0000-0000-0000-000000000021', 'super_admin');
SET LOCAL session_replication_role = origin;
SET LOCAL request.jwt.claim.sub = 'a1202100-0000-0000-0000-000000000021';
SET LOCAL request.jwt.claim.role = 'authenticated';
SET LOCAL request.headers = '{"host":"preview.supabase.co"}';

INSERT INTO public.products (id, name, category, sku, hsn_code, production_department)
 VALUES ('a1202100-0000-0000-0000-000000000022', 'Synthetic claim fixture',
 'sweets', 'MEDIA-CLAIM-TEST', '1905', 'arabic_sweets');
UPDATE public.products SET is_active = true, visible_in_catalog = true, is_catalogue_ready = true,
  hero_image_url = 'https://cdn.example.test/existing-hero.jpg'
 WHERE id = 'a1202100-0000-0000-0000-000000000022';
INSERT INTO storage.buckets (id, name, public) VALUES
 ('product-media-staging', 'product-media-staging', false),
 ('product-media', 'product-media', true) ON CONFLICT (id) DO NOTHING;
INSERT INTO storage.objects (bucket_id, name, owner_id) VALUES
 ('product-media-staging', 'products/MEDIA-CLAIM-TEST/submissions/fixture.jpg',
 'a1202100-0000-0000-0000-000000000021');
INSERT INTO public.catalogue_media_submissions
 (id, source_app, target_table, operation, payload, status, submitted_by)
 VALUES ('a1202100-0000-0000-0000-000000000023', 'catalogue_app', 'products', 'create',
 '{"product_id":"a1202100-0000-0000-0000-000000000022","type":"hero_image","storagePath":"products/MEDIA-CLAIM-TEST/submissions/fixture.jpg"}',
 'pending_approval', 'a1202100-0000-0000-0000-000000000021');
INSERT INTO public.catalogue_media_submissions
 (id, source_app, target_table, operation, payload, status, submitted_by)
 VALUES ('a1202100-0000-0000-0000-000000000024', 'catalogue_app', 'products', 'create',
 '{"product_id":"a1202100-0000-0000-0000-000000000022","type":"hero_image","file_url":"https://preview.supabase.co/storage/v1/object/public/product-media/products/a1202100-0000-0000-0000-000000000022/promoted/forged.jpg"}',
 'pending_approval', 'a1202100-0000-0000-0000-000000000021'),
 ('a1202100-0000-0000-0000-000000000025', 'catalogue_app', 'products', 'create',
 '{"product_id":"a1202100-0000-0000-0000-000000000022","type":"hero_image","file_url":"https://cdn.example.test/legacy.jpg?note=/storage/v1/object/public/product-media/products/fixture/promoted/photo.jpg"}',
 'pending_approval', 'a1202100-0000-0000-0000-000000000021');
SET LOCAL ROLE authenticated;
SELECT throws_ok($$SELECT public.approve_catalogue_media_submission('a1202100-0000-0000-0000-000000000023')$$,
 'Media create draft requires file_url in payload', 'legacy wrapper holds the staged draft');
SELECT throws_ok($$SELECT public.approve_catalogue_media_submission('a1202100-0000-0000-0000-000000000024')$$,
 'Governed media approval requires a confirmed promotion claim', 'legacy wrapper cannot approve a governed object URL without its draft claim');
SELECT lives_ok($$SELECT public.approve_catalogue_media_submission('a1202100-0000-0000-0000-000000000025')$$,
 'governed-looking query text does not affect an ordinary durable URL');
RESET ROLE;
SELECT is((SELECT hero_image_url FROM public.published_products_v1()
 WHERE product_id = 'a1202100-0000-0000-0000-000000000022'),
 'https://cdn.example.test/existing-hero.jpg', 'refused approvals preserve the current published hero');

CREATE TEMP TABLE media_claim_lost AS
 SELECT public.catalogue_media_promotion_claim_v1('a1202100-0000-0000-0000-000000000023',
 'a1202100-0000-0000-0000-000000000031') AS result;
SELECT is(public.catalogue_media_promotion_claim_v1('a1202100-0000-0000-0000-000000000023',
 'a1202100-0000-0000-0000-000000000031')->>'claim_token',
 (SELECT result->>'claim_token' FROM media_claim_lost), 'same request recovers lost claim response');
SELECT isnt((SELECT result->>'claim_token' FROM media_claim_lost),
 'a1202100-0000-0000-0000-000000000031', 'request nonce is not a caller-selected Storage key');
UPDATE public.catalogue_media_promotion_claims_v1 SET lease_expires_at = now() - interval '1 second'
 WHERE draft_id = 'a1202100-0000-0000-0000-000000000023';
CREATE TEMP TABLE media_claim_test_a AS
 SELECT public.catalogue_media_promotion_claim_v1('a1202100-0000-0000-0000-000000000023') AS result;
SELECT isnt((SELECT result->>'claim_token' FROM media_claim_lost),
 (SELECT result->>'claim_token' FROM media_claim_test_a), 'expired unstarted claim can be replaced');
SELECT ok(NOT public.catalogue_media_promotion_copy_started_v1('a1202100-0000-0000-0000-000000000023',
 (SELECT (result->>'claim_token')::uuid FROM media_claim_lost)), 'old worker cannot start copy');
SELECT ok(NOT has_function_privilege('authenticated','public.catalogue_media_promotion_copy_started_v1(uuid,uuid)','EXECUTE'), 'dispatch fence is server only');
SELECT ok(public.catalogue_media_promotion_copy_started_v1('a1202100-0000-0000-0000-000000000023',
 (SELECT (result->>'claim_token')::uuid FROM media_claim_test_a)), 'A obtains dispatch fence');
SELECT ok(NOT public.catalogue_media_promotion_copy_started_v1('a1202100-0000-0000-0000-000000000023',
 (SELECT (result->>'claim_token')::uuid FROM media_claim_test_a)), 'dispatch fence is one shot');
SELECT is((SELECT result->>'state' FROM media_claim_test_a), 'claimed', 'attempt A claimed');
SELECT is(public.catalogue_media_promotion_claim_v1('a1202100-0000-0000-0000-000000000023')->>'state',
 'busy', 'live claim cannot be displaced');
SELECT ok(NOT has_function_privilege('authenticated', 'public.catalogue_media_promotion_copy_confirmed_v1(uuid,uuid)', 'EXECUTE')
 AND NOT has_function_privilege('authenticated', 'public.catalogue_media_promotion_cleanup_done_v1(uuid,uuid)', 'EXECUTE'),
 'only trusted worker can confirm copy and completed cleanup');
UPDATE public.catalogue_media_promotion_claims_v1 SET lease_expires_at = now() - interval '1 second'
 WHERE draft_id = 'a1202100-0000-0000-0000-000000000023';
SELECT is(public.catalogue_media_promotion_claim_v1('a1202100-0000-0000-0000-000000000023')->>'state',
 'recovery_pending', 'expired unresolved claim evidence remains queryable');
SELECT is(public.catalogue_media_promotion_release_v1('a1202100-0000-0000-0000-000000000023',
 (SELECT (result->>'claim_token')::uuid FROM media_claim_test_a))->>'reason',
 'copy_outcome_unknown', 'unconfirmed copy cannot be released even after expiry');
SELECT ok(public.catalogue_media_promotion_copy_confirmed_v1('a1202100-0000-0000-0000-000000000023',
 (SELECT (result->>'claim_token')::uuid FROM media_claim_test_a)), 'simulate trusted completed copy acknowledgement for A');
SELECT is(public.catalogue_media_promotion_release_v1('a1202100-0000-0000-0000-000000000023',
 (SELECT (result->>'claim_token')::uuid FROM media_claim_test_a))->>'cleanup_allowed',
 'true', 'A can enter governed cleanup');
UPDATE public.catalogue_media_promotion_claims_v1 SET lease_expires_at = now() - interval '1 second'
 WHERE draft_id = 'a1202100-0000-0000-0000-000000000023';
SELECT is(public.catalogue_media_promotion_claim_v1('a1202100-0000-0000-0000-000000000023')->>'state',
 'cleanup_pending', 'expired cleanup remains held');
SELECT ok(public.catalogue_media_promotion_cleanup_done_v1('a1202100-0000-0000-0000-000000000023',
 (SELECT (result->>'claim_token')::uuid FROM media_claim_test_a)), 'A cleanup recorded');
CREATE TEMP TABLE media_claim_test_b AS
 SELECT public.catalogue_media_promotion_claim_v1('a1202100-0000-0000-0000-000000000023') AS result;
SELECT is((SELECT result->>'state' FROM media_claim_test_b), 'claimed', 'successor B claimed');
SELECT isnt((SELECT result->>'promoted_path' FROM media_claim_test_a),
 (SELECT result->>'promoted_path' FROM media_claim_test_b), 'successor B key differs from A');
-- A is already cleaned in the fixture; only B's metadata exists.
INSERT INTO storage.objects (bucket_id, name)
 SELECT 'product-media', result->>'promoted_path' FROM media_claim_test_b;
SELECT ok(public.catalogue_media_promotion_copy_started_v1('a1202100-0000-0000-0000-000000000023',
 (SELECT (result->>'claim_token')::uuid FROM media_claim_test_b)), 'B obtains dispatch fence');
SELECT ok(public.catalogue_media_promotion_copy_confirmed_v1('a1202100-0000-0000-0000-000000000023',
 (SELECT (result->>'claim_token')::uuid FROM media_claim_test_b)), 'simulate trusted completed copy acknowledgement for B');
SELECT lives_ok($$SELECT public.approve_catalogue_media_with_promotion_v1(
 'a1202100-0000-0000-0000-000000000023',
 'https://preview.supabase.co/storage/v1/object/public/product-media/' ||
 (SELECT result->>'promoted_path' FROM media_claim_test_b),
 (SELECT (result->>'claim_token')::uuid FROM media_claim_test_b))$$,
 'B approves its own copied object through actual dispatcher');
SELECT is((SELECT hero_image_url FROM public.published_products_v1()
 WHERE product_id = 'a1202100-0000-0000-0000-000000000022'),
 'https://preview.supabase.co/storage/v1/object/public/product-media/' ||
 (SELECT result->>'promoted_path' FROM media_claim_test_b), 'the promoted hero is published atomically');
SELECT is((SELECT pm.audience FROM public.product_media pm
  JOIN public.catalogue_media_submissions approved ON approved.target_record_id = pm.id
  WHERE approved.id = 'a1202100-0000-0000-0000-000000000023'),
  'consumer_catalogue', 'the publication-hold trigger marks the first promoted hero consumer_catalogue (06a-pre)');
INSERT INTO public.catalogue_media_submissions
 (id, source_app, target_table, target_record_id, operation, payload, status, submitted_by)
 SELECT patch.id, 'catalogue_app', 'products', approved.target_record_id,
   'update', patch.payload, 'pending_approval', approved.submitted_by
 FROM public.catalogue_media_submissions approved
 CROSS JOIN (VALUES
   ('a1202100-0000-0000-0000-000000000026'::uuid,
    '{"product_id":"a1202100-0000-0000-0000-000000000022","type":"hero_image","alt_text":"Updated alt text"}'::jsonb),
   ('a1202100-0000-0000-0000-00000000002b'::uuid,
    jsonb_build_object('product_id', 'a1202100-0000-0000-0000-000000000022',
      'type', 'hero_image', 'alt_text', 'Retained URL edit', 'file_url',
      'https://preview.supabase.co/storage/v1/object/public/product-media/' ||
      (SELECT result->>'promoted_path' FROM media_claim_test_b))),
   ('a1202100-0000-0000-0000-000000000027'::uuid,
    '{"product_id":"a1202100-0000-0000-0000-000000000022","type":"hero_image","file_url":"https://preview.supabase.co/storage/v1/object/public/product-media/products/a1202100-0000-0000-0000-000000000022/promoted/forged.jpg"}'::jsonb)
 ) patch(id, payload)
 WHERE approved.id = 'a1202100-0000-0000-0000-000000000023';
SET LOCAL ROLE authenticated;
SELECT lives_ok($$SELECT public.approve_catalogue_media_submission('a1202100-0000-0000-0000-000000000026')$$,
 'named reviewer approval can edit metadata for a proven promoted object');
SELECT lives_ok($$SELECT public.approve_catalogue_media_submission('a1202100-0000-0000-0000-00000000002b')$$,
 'metadata-only update explicitly retaining file_url is accepted');
SELECT throws_ok($$SELECT public.approve_catalogue_media_submission('a1202100-0000-0000-0000-000000000027')$$,
 'Approved promoted media URL cannot be replaced by a metadata update', 'metadata approval does not permit changing the governed URL');
RESET ROLE;
SELECT is((SELECT alt_text FROM public.product_media pm
 JOIN public.catalogue_media_submissions approved ON approved.target_record_id = pm.id
 WHERE approved.id = 'a1202100-0000-0000-0000-000000000023'),
 'Retained URL edit', 'retained URL metadata edit reaches the approved asset');
-- SQL tests never delete Storage metadata directly. A real delayed deletion
-- must be exercised through the isolated Storage API integration gate.
SELECT is(public.catalogue_media_promotion_release_v1('a1202100-0000-0000-0000-000000000023',
 (SELECT (result->>'claim_token')::uuid FROM media_claim_test_a))->>'cleanup_allowed',
 'false', 'stale A claim cannot authorize cleanup of B');
SELECT ok(EXISTS (SELECT 1 FROM storage.objects WHERE bucket_id = 'product-media'
 AND name = (SELECT result->>'promoted_path' FROM media_claim_test_b)),
 'B object remains intact after stale A release refusal');
SELECT is((SELECT payload->'promotion'->>'promoted_path' FROM public.catalogue_media_submissions
 WHERE id = 'a1202100-0000-0000-0000-000000000023'),
 (SELECT result->>'promoted_path' FROM media_claim_test_b), 'approved provenance retains B key');
SELECT is(public.catalogue_media_promotion_release_v1('a1202100-0000-0000-0000-000000000023',
 (SELECT (result->>'claim_token')::uuid FROM media_claim_test_b))->>'cleanup_allowed',
 'false', 'approved B object cannot be released for cleanup');

INSERT INTO public.catalogue_media_submissions
 (id, source_app, target_table, operation, payload, status, submitted_by)
 VALUES ('a1202100-0000-0000-0000-000000000028', 'catalogue_app', 'products', 'create',
 '{"product_id":"a1202100-0000-0000-0000-000000000022","type":"raw_photo","storagePath":"products/MEDIA-CLAIM-TEST/submissions/fixture.jpg"}',
 'pending_approval', 'a1202100-0000-0000-0000-000000000021');
CREATE TEMP TABLE media_claim_test_raw AS
 SELECT public.catalogue_media_promotion_claim_v1('a1202100-0000-0000-0000-000000000028') AS result;
INSERT INTO storage.objects (bucket_id, name)
 SELECT 'product-media', result->>'promoted_path' FROM media_claim_test_raw;
SELECT public.catalogue_media_promotion_copy_started_v1('a1202100-0000-0000-0000-000000000028',
 (SELECT (result->>'claim_token')::uuid FROM media_claim_test_raw));
SELECT public.catalogue_media_promotion_copy_confirmed_v1('a1202100-0000-0000-0000-000000000028',
 (SELECT (result->>'claim_token')::uuid FROM media_claim_test_raw));
SELECT lives_ok($$SELECT public.approve_catalogue_media_with_promotion_v1(
 'a1202100-0000-0000-0000-000000000028',
 'https://preview.supabase.co/storage/v1/object/public/product-media/' ||
 (SELECT result->>'promoted_path' FROM media_claim_test_raw),
 (SELECT (result->>'claim_token')::uuid FROM media_claim_test_raw))$$,
 'approving a promoted nonhero succeeds');
SELECT is((SELECT hero_image_url FROM public.published_products_v1()
 WHERE product_id = 'a1202100-0000-0000-0000-000000000022'),
 'https://preview.supabase.co/storage/v1/object/public/product-media/' ||
 (SELECT result->>'promoted_path' FROM media_claim_test_b), 'a promoted nonhero leaves the current hero intact');
INSERT INTO public.catalogue_media_submissions
 (id, source_app, target_table, target_record_id, operation, payload, status, submitted_by)
 SELECT patch.id, 'catalogue_app', 'products', approved.target_record_id, 'update',
   jsonb_build_object('product_id', approved.payload->>'product_id', 'type', ' hero_image ', 'alt_text', 'Reviewer edit',
     'file_url', approved.payload->>'file_url'),
   'pending_approval', approved.submitted_by
 FROM (VALUES
   ('a1202100-0000-0000-0000-000000000029'::uuid, 'a1202100-0000-0000-0000-000000000028'::uuid),
   ('a1202100-0000-0000-0000-00000000002a'::uuid, 'a1202100-0000-0000-0000-000000000023'::uuid)
 ) patch(id, original)
 JOIN public.catalogue_media_submissions approved ON approved.id = patch.original;
SET LOCAL ROLE authenticated;
SELECT lives_ok($$SELECT public.approve_catalogue_media_submission('a1202100-0000-0000-0000-000000000029')$$,
 'a reviewer can change a promoted nonhero to hero with a whitespace-padded type');
RESET ROLE;
SELECT is((SELECT hero_image_url FROM public.published_products_v1()
 WHERE product_id = 'a1202100-0000-0000-0000-000000000022'),
 'https://preview.supabase.co/storage/v1/object/public/product-media/' ||
 (SELECT result->>'promoted_path' FROM media_claim_test_raw), 'the normalized reviewer type change publishes the proven copy');
SELECT is((SELECT pm.audience FROM public.product_media pm
  JOIN public.catalogue_media_submissions approved ON approved.target_record_id = pm.id
  WHERE approved.id = 'a1202100-0000-0000-0000-000000000028'),
  'consumer_catalogue', 'the promoted hero media row carries consumer_catalogue (06a-pre)');
SELECT is((SELECT pm.type::text FROM public.product_media pm
  JOIN public.catalogue_media_submissions approved ON approved.target_record_id = pm.id
  WHERE approved.id = 'a1202100-0000-0000-0000-000000000028'),
  'hero_image', 'the approved media row stores the canonical hero type');
SET LOCAL ROLE authenticated;
SELECT lives_ok($$SELECT public.approve_catalogue_media_submission('a1202100-0000-0000-0000-00000000002a')$$,
 'a reviewer can edit the alt text of the previously selected hero');
RESET ROLE;
SELECT is((SELECT hero_image_url FROM public.published_products_v1()
 WHERE product_id = 'a1202100-0000-0000-0000-000000000022'),
 'https://preview.supabase.co/storage/v1/object/public/product-media/' ||
 (SELECT result->>'promoted_path' FROM media_claim_test_raw), 'editing the prior hero with a whitespace-padded type does not republish it');

select * from finish();
rollback;
