-- Contract for 20261217130000_buyer_product_alias_projection.sql.
BEGIN;
SELECT plan(6);
SET LOCAL session_replication_role = replica;
INSERT INTO auth.users (id) VALUES ('a1040000-0000-4000-8000-000000000001');
INSERT INTO public.companies (id, business_name, status, is_frozen)
VALUES ('a1040000-0000-4000-8000-000000000002', 'Alias buyer test', 'active', false);
INSERT INTO public.profiles (id, company_id, is_approved, status, role)
VALUES ('a1040000-0000-4000-8000-000000000001', 'a1040000-0000-4000-8000-000000000002', true, 'approved', 'b2b_buyer');
INSERT INTO public.products (id, name, category, sku, hsn_code, is_active, visible_in_catalog, is_catalogue_ready)
VALUES
 ('a1040000-0000-4000-8000-000000000003', 'Published', 'bulk_sweets', 'P104-PUB', '1704', true, true, true),
 ('a1040000-0000-4000-8000-000000000004', 'Hidden', 'bulk_sweets', 'P104-HIDDEN', '1704', true, false, true);
INSERT INTO public.product_aliases (product_id, alias_text, canonical_name)
VALUES ('a1040000-0000-4000-8000-000000000003', 'p104 published', 'Published'),
       ('a1040000-0000-4000-8000-000000000004', 'p104 hidden', 'Hidden'),
       (NULL, 'p104 unlinked', 'Unlinked');
SET LOCAL session_replication_role = origin;

SET LOCAL ROLE anon;
SELECT throws_ok($$SELECT * FROM public.buyer_product_aliases_v1()$$,'42501',NULL,'anon cannot execute');
RESET ROLE;
SET LOCAL ROLE authenticated;
SET LOCAL request.jwt.claim.sub = 'a1040000-0000-4000-8000-000000000001';
SELECT results_eq(
  $$SELECT product_id, alias_text FROM public.buyer_product_aliases_v1() WHERE alias_text LIKE 'p104 %'$$,
  $$VALUES ('a1040000-0000-4000-8000-000000000003'::uuid, 'p104 published'::text)$$,
  'buyer sees only the published linked alias');
SELECT is((SELECT count(*) FROM public.product_aliases),0::bigint,'buyer has no raw alias rows');
SELECT throws_ok($$INSERT INTO public.product_aliases (alias_text,canonical_name) VALUES ('p104 write','Denied')$$,
  '42501',NULL,'buyer cannot write aliases');
SELECT is(pg_get_function_result('public.buyer_product_aliases_v1()'::regprocedure),
  'TABLE(product_id uuid, alias_text text)', 'output excludes internal metadata');
SET LOCAL request.jwt.claim.sub = 'a1040000-0000-4000-8000-000000000099';
SELECT is((SELECT count(*) FROM public.buyer_product_aliases_v1()),0::bigint,'ineligible identity sees no aliases');
SELECT * FROM finish();
ROLLBACK;
