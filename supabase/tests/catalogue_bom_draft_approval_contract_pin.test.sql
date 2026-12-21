-- Contract pin (test-only, no behavioural change): BOM draft approval is intentionally unmapped (Core #727).
-- approve_catalogue_bom_draft() delegates to approve_catalogue_draft_internal('catalogue_bom_drafts', ...), which has
-- no BOM branch and falls through to a blocked, audited, ok=false result. This file pins that so it can never turn into
-- a silent success: ok=false, blocked audit row, draft stays pending, product_bom untouched, unknown table raises,
-- and a contributor cannot write product_bom directly. Changing any of this needs a new mapping spec and PR.
begin;
select plan(12);

select has_function('public', 'approve_catalogue_bom_draft', array['uuid'], 'approve_catalogue_bom_draft(uuid) exists');

-- Fixtures (owner, triggers off): two identities, a product with one seed BOM line, and one pending BOM draft.
set local session_replication_role = replica;
insert into auth.users (id, email) values
  ('b1200000-0000-4000-8000-000000000001', 'bomrev@example.invalid'),
  ('b1200000-0000-4000-8000-000000000002', 'bomcon@example.invalid');
insert into public.users (id, role) values
  ('b1200000-0000-4000-8000-000000000001', 'super_admin'),
  ('b1200000-0000-4000-8000-000000000002', 'catalogue_contributor');
insert into public.products (id, name, category, sku, hsn_code, production_department) values
  ('b1200000-0000-4000-8000-0000000000a1', 'BOM Pin Parent', 'sweets', 'BOMPIN-PARENT', '1905', 'fusion_sweets'),
  ('b1200000-0000-4000-8000-0000000000a2', 'BOM Pin Component', 'sweets', 'BOMPIN-COMP', '1905', 'fusion_sweets');
insert into public.product_bom (product_id, component_product_id, component_name, quantity_per_unit) values
  ('b1200000-0000-4000-8000-0000000000a1', 'b1200000-0000-4000-8000-0000000000a2', 'BOMPIN seed line', 1);
insert into public.catalogue_bom_drafts (id, source_app, target_table, operation, payload, status, submitted_by) values
  ('b1200000-0000-4000-8000-0000000000d1', 'catalogue_app', 'product_bom', 'create',
   jsonb_build_object('product_id', 'b1200000-0000-4000-8000-0000000000a1', 'component_product_id', 'b1200000-0000-4000-8000-0000000000a2',
     'component_name', 'BOMPIN draft line', 'quantity_per_unit', 2, 'is_primary_food_pack', true, 'must_be_premade', true),
   'pending_approval', 'b1200000-0000-4000-8000-000000000002');
set local session_replication_role = origin;

create temp table bom_pin_result (j jsonb);
grant all on bom_pin_result to authenticated;

-- A. Contributor cannot write product_bom directly.
set local role authenticated;
set local request.jwt.claim.role = 'authenticated';
set local request.jwt.claim.sub = 'b1200000-0000-4000-8000-000000000002';
select throws_ok($$insert into public.product_bom (product_id, component_product_id, component_name, quantity_per_unit)
  values ('b1200000-0000-4000-8000-0000000000a1', 'b1200000-0000-4000-8000-0000000000a2', 'BOMPIN contributor direct', 1)$$,
  '42501', null, 'contributor direct INSERT into product_bom is denied (42501)');
with changed as (update public.product_bom set must_be_premade = true where component_name = 'BOMPIN seed line' returning 1)
  select is(count(*)::int, 0, 'contributor direct UPDATE of product_bom changes no rows') from changed;
with changed as (delete from public.product_bom where component_name = 'BOMPIN seed line' returning 1)
  select is(count(*)::int, 0, 'contributor direct DELETE on product_bom removes no rows') from changed;
reset role;

-- B. Before approval: the draft exists, pending, and nothing from it is on product_bom.
select ok(exists (select 1 from public.catalogue_bom_drafts where id = 'b1200000-0000-4000-8000-0000000000d1' and status = 'pending_approval'),
  'the BOM draft is pending_approval before the reviewer acts');

-- C. Reviewer approval attempt: explicit blocked result, never a silent success.
set local role authenticated;
set local request.jwt.claim.role = 'authenticated';
set local request.jwt.claim.sub = 'b1200000-0000-4000-8000-000000000001';
insert into bom_pin_result select public.approve_catalogue_bom_draft('b1200000-0000-4000-8000-0000000000d1');
reset role;

select is((select j ->> 'ok' from bom_pin_result), 'false', 'approve_catalogue_bom_draft returns ok = false');
select is((select j ->> 'action' from bom_pin_result), 'approve_blocked_mapping_not_finalized', 'action is approve_blocked_mapping_not_finalized');
select is((select j ->> 'draft_table' from bom_pin_result), 'catalogue_bom_drafts', 'result names catalogue_bom_drafts');
select is((select count(*)::int from public.catalogue_approval_audit
  where draft_table = 'catalogue_bom_drafts' and draft_id = 'b1200000-0000-4000-8000-0000000000d1'
    and action = 'approve_blocked_mapping_not_finalized' and performed_by = 'b1200000-0000-4000-8000-000000000001'),
  1, 'exactly one blocked audit row is written, attributed to the reviewer');
select ok(exists (select 1 from public.catalogue_bom_drafts where id = 'b1200000-0000-4000-8000-0000000000d1'
    and status = 'pending_approval' and reviewed_by is null),
  'the draft stays pending_approval and unreviewed');
select ok((select count(*) from public.product_bom where product_id = 'b1200000-0000-4000-8000-0000000000a1') = 1
  and not exists (select 1 from public.product_bom where component_name = 'BOMPIN draft line'),
  'product_bom gained no row: only the seed line remains and no draft flags landed');

-- D. An unknown draft table fails closed with an explicit exception (run as the owner with the reviewer identity).
select set_config('request.jwt.claim.sub', 'b1200000-0000-4000-8000-000000000001', true);
select set_config('request.jwt.claim.role', 'authenticated', true);
select throws_ok($$select public.approve_catalogue_draft_internal('not_a_draft_table', 'b1200000-0000-4000-8000-0000000000d1')$$,
  'P0001', 'Unsupported draft table: not_a_draft_table', 'an unknown draft table raises an explicit exception');

select * from finish();
rollback;
