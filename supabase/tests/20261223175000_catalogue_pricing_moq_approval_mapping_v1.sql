-- Contract coverage for 20261223175000_catalogue_pricing_moq_approval_mapping_v1. All values are synthetic.
begin;
select plan(47);

insert into auth.users (id, email) values
  ('c1750000-0000-4000-8000-000000000001', 'pmam-reviewer@example.invalid'),
  ('c1750000-0000-4000-8000-000000000002', 'pmam-contributor@example.invalid');
insert into public.users (id, role) values
  ('c1750000-0000-4000-8000-000000000001', 'super_admin'),
  ('c1750000-0000-4000-8000-000000000002', 'catalogue_contributor');

set local session_replication_role = replica;
insert into public.products (id, name, category, sku, hsn_code, production_department) values
  ('c1750000-0000-4000-8000-0000000000a1', 'PMAM One', 'sweets', 'PMAM-1', '1905', 'fusion_sweets'),
  ('c1750000-0000-4000-8000-0000000000a2', 'PMAM Two', 'sweets', 'PMAM-2', '1905', 'fusion_sweets');
insert into public.products (id, name, category, sku, hsn_code, production_department, increment_value) values
  ('c1750000-0000-4000-8000-0000000000a3', 'PMAM Three', 'sweets', 'PMAM-3', '1905', 'fusion_sweets', 2);
set local session_replication_role = origin;

insert into public.product_pricing_rules (id, product_id, price_channel, price_type, base_price, calculated_price, uom, approval_status, tax_inclusive, notes, updated_at) values
  ('c1750000-0000-4000-8000-0000000000b1', 'c1750000-0000-4000-8000-0000000000a2', 'b2b', 'fixed_price', 0, 0, 'kg', 'approved', false, 'keep me', now() - interval '2 days'),
  ('c1750000-0000-4000-8000-0000000000b2', 'c1750000-0000-4000-8000-0000000000a2', 'export', 'fixed_price', 11, 11, 'kg', 'approved', false, null, now() - interval '2 days');
insert into public.product_moq_rules (id, product_id, channel, moq_applicable, moq_value, moq_uom, increment_value, increment_uom, updated_at) values
  ('c1750000-0000-4000-8000-0000000000c1', 'c1750000-0000-4000-8000-0000000000a2', 'b2b', true, 2, 'kg', 1, 'kg', now() - interval '2 days');

create function pg_temp.pd(p_n int, p_op text, p_target uuid, p_payload jsonb, p_at timestamptz default now()) returns void language sql as $$
  insert into public.catalogue_pricing_drafts (id, operation, target_record_id, payload, status, submitted_by, submitted_at)
  values (('c1750000-0000-4000-8000-0000000001' || lpad(p_n::text, 2, '0'))::uuid, p_op, p_target,
    jsonb_build_object('scope', 'product_pricing_rule') || p_payload, 'pending_approval', 'c1750000-0000-4000-8000-000000000002', p_at) $$;
create function pg_temp.md(p_n int, p_op text, p_target uuid, p_payload jsonb, p_at timestamptz default now()) returns void language sql as $$
  insert into public.catalogue_moq_drafts (id, operation, target_record_id, payload, status, submitted_by, submitted_at)
  values (('c1750000-0000-4000-8000-0000000002' || lpad(p_n::text, 2, '0'))::uuid, p_op, p_target,
    jsonb_build_object('scope', 'product_moq_rule') || p_payload, 'pending_approval', 'c1750000-0000-4000-8000-000000000002', p_at) $$;

-- a1 has no rules yet; a2 has a zero B2B price, an export price and one MOQ rule.
select pg_temp.pd(1, 'create', null, '{"product_id":"c1750000-0000-4000-8000-0000000000a1","price_channel":"b2b","price_type":"fixed_price","base_price":100,"calculated_price":100,"currency":"INR","uom":"box","gst_rate":5,"tax_inclusive":false,"approval_status":"draft"}');
select pg_temp.pd(2, 'update', 'c1750000-0000-4000-8000-0000000000b1', '{"product_id":"c1750000-0000-4000-8000-0000000000a2","price_channel":"b2b","price_type":"fixed_price","base_price":200,"calculated_price":200,"uom":"kg","gst_rate":5}');
select pg_temp.pd(3, 'create', null, '{"product_id":"c1750000-0000-4000-8000-0000000000a2","price_channel":"b2b","price_type":"fixed_price","base_price":9,"calculated_price":9,"uom":"kg","gst_rate":5}');
select pg_temp.pd(4, 'create', null, '{"product_id":"c1750000-0000-4000-8000-0000000000a1","price_channel":"export","price_type":"fixed_price","base_price":0,"calculated_price":0,"uom":"kg","gst_rate":5}');
select pg_temp.pd(5, 'update', 'c1750000-0000-4000-8000-0000000000b1', '{"product_id":"c1750000-0000-4000-8000-0000000000a2","price_channel":"b2b","price_type":"fixed_price","base_price":7,"calculated_price":7,"uom":"kg","gst_rate":null}', now() + interval '1 minute');
select pg_temp.pd(6, 'update', 'c1750000-0000-4000-8000-0000000000b2', '{"product_id":"c1750000-0000-4000-8000-0000000000a2","price_channel":"export","price_type":"fixed_price","base_price":7,"calculated_price":7,"uom":"kg"}', now() - interval '3 days');
select pg_temp.pd(7, 'update', 'c1750000-0000-4000-8000-0000000000b2', '{"product_id":"c1750000-0000-4000-8000-0000000000a1","price_channel":"export","price_type":"fixed_price","base_price":7,"calculated_price":7,"uom":"kg"}');
select pg_temp.pd(8, 'delete_request', 'c1750000-0000-4000-8000-0000000000b2', '{"product_id":"c1750000-0000-4000-8000-0000000000a2","price_channel":"export"}');
select pg_temp.pd(9, 'create', null, '{"product_id":"c1750000-0000-4000-8000-0000000000a1","price_channel":"horeca","price_type":"quotation_based","base_price":50,"calculated_price":50}');
select pg_temp.pd(10, 'create', null, '{"product_id":"c1750000-0000-4000-8000-0000000000a1","price_channel":"retail","price_type":"fixed_price","base_price":10,"calculated_price":12,"uom":"kg"}');
select pg_temp.pd(11, 'create', null, '{"product_id":"c1750000-0000-4000-8000-0000000000a1","price_channel":"retail","price_type":"fixed_price","base_price":10,"calculated_price":10,"uom":"kg","valid_from":"2027-02-01","valid_until":"2027-01-01"}');
select pg_temp.pd(12, 'create', null, '{"product_id":"c1750000-0000-4000-8000-0000000000a1","price_channel":"bulk","price_type":"fixed_price","base_price":10,"calculated_price":10,"uom":"kg","scope":"something_else"}');

select pg_temp.md(1, 'create', null, '{"product_id":"c1750000-0000-4000-8000-0000000000a1","channel":"b2b","moq_applicable":true,"moq_value":12,"moq_uom":"box","increment_value":12,"increment_uom":"box","min_carton_qty":12}');
select pg_temp.md(2, 'update', 'c1750000-0000-4000-8000-0000000000c1', '{"product_id":"c1750000-0000-4000-8000-0000000000a2","channel":"b2b","moq_applicable":true,"moq_value":3,"moq_uom":"kg","increment_value":1,"increment_uom":"kg","min_carton_qty":null}');
select pg_temp.md(3, 'create', null, '{"product_id":"c1750000-0000-4000-8000-0000000000a2","channel":"b2b","moq_applicable":true,"moq_value":9,"moq_uom":"kg"}');
select pg_temp.md(4, 'create', null, '{"product_id":"c1750000-0000-4000-8000-0000000000a1","channel":"export","moq_applicable":true,"moq_value":0,"moq_uom":"kg"}');
select pg_temp.md(5, 'create', null, '{"product_id":"c1750000-0000-4000-8000-0000000000a1","channel":"export","moq_applicable":true,"moq_value":5,"moq_uom":"box","increment_value":1,"min_carton_qty":-4}');
select pg_temp.md(6, 'delete_request', 'c1750000-0000-4000-8000-0000000000c1', '{"product_id":"c1750000-0000-4000-8000-0000000000a2","channel":"b2b"}', now() + interval '1 minute');
select pg_temp.md(7, 'create', null, '{"product_id":"c1750000-0000-4000-8000-0000000000a1","channel":"retail","moq_applicable":true,"moq_value":5,"moq_uom":"box","increment_value":2,"min_carton_qty":4}');
-- 08: the draft has no step, so buyers get the product's own step of 2. 09 and 10: a B2B rule for one customer type.
select pg_temp.md(8, 'create', null, '{"product_id":"c1750000-0000-4000-8000-0000000000a3","channel":"b2b","moq_applicable":true,"moq_value":5,"moq_uom":"kg","min_carton_qty":4}');
select pg_temp.md(9, 'create', null, '{"product_id":"c1750000-0000-4000-8000-0000000000a3","channel":"b2b","customer_type":"distributor","moq_applicable":true,"moq_value":5,"moq_uom":"kg"}');
select pg_temp.md(10, 'create', null, '{"product_id":"c1750000-0000-4000-8000-0000000000a3","channel":"export","customer_type":"distributor","moq_applicable":true,"moq_value":5,"moq_uom":"kg"}');
select pg_temp.md(11, 'create', null, '{"product_id":"c1750000-0000-4000-8000-0000000000a3","channel":"b2b","moq_applicable":true,"moq_value":6,"moq_uom":"kg","min_carton_qty":4}');
-- 12 is submitted at the moment this transaction started, before the MOQ update below writes the rule.
select pg_temp.md(12, 'update', 'c1750000-0000-4000-8000-0000000000c1', '{"product_id":"c1750000-0000-4000-8000-0000000000a2","channel":"b2b","moq_applicable":true,"moq_value":7,"moq_uom":"kg"}');

create temp table r (n int, j jsonb);
grant all on r to authenticated;

select ok(not has_function_privilege('anon', 'public.approve_catalogue_pricing_draft(uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.approve_catalogue_moq_draft(uuid)', 'EXECUTE'), 'anon cannot call either approval');
select ok(has_function_privilege('authenticated', 'public.approve_catalogue_pricing_draft(uuid)', 'EXECUTE')
  and has_function_privilege('authenticated', 'public.approve_catalogue_moq_draft(uuid)', 'EXECUTE'), 'signed-in staff keep both approvals');

set local role authenticated;
set local request.jwt.claim.role = 'authenticated';
set local request.jwt.claim.sub = 'c1750000-0000-4000-8000-000000000002';
select throws_ok($$select public.approve_catalogue_pricing_draft('c1750000-0000-4000-8000-000000000101')$$, 'P0001', 'Catalogue reviewer permission required', 'a contributor cannot approve a price');
select throws_ok($$select public.approve_catalogue_moq_draft('c1750000-0000-4000-8000-000000000201')$$, 'P0001', 'Catalogue reviewer permission required', 'a contributor cannot approve an MOQ');

set local request.jwt.claim.sub = 'c1750000-0000-4000-8000-000000000001';
insert into r select 1, public.approve_catalogue_pricing_draft('c1750000-0000-4000-8000-000000000101');
insert into r select 2, public.approve_catalogue_pricing_draft('c1750000-0000-4000-8000-000000000102');
insert into r select 3, public.approve_catalogue_moq_draft('c1750000-0000-4000-8000-000000000201');
insert into r select 4, public.approve_catalogue_moq_draft('c1750000-0000-4000-8000-000000000202');
reset role;

-- Prices
select ok((select (j ->> 'ok')::boolean and j ->> 'action' = 'approved' and j ->> 'draft_table' = 'catalogue_pricing_drafts' from r where n = 1), 'price create reports approved');
select ok((select calculated_price = 100 and base_price = 100 and uom = 'box' and gst_rate = 5 and not tax_inclusive and currency = 'INR'
    and approval_status = 'approved' and approved_by = 'c1750000-0000-4000-8000-000000000001' and approved_at is not null
  from public.product_pricing_rules where product_id = 'c1750000-0000-4000-8000-0000000000a1' and price_channel = 'b2b'), 'price create writes one approved rule');
select ok((select d.status = 'approved' and d.reviewed_by = 'c1750000-0000-4000-8000-000000000001' and d.target_record_id = p.id and (r.j ->> 'target_record_id')::uuid = p.id
  from public.catalogue_pricing_drafts d, public.product_pricing_rules p, r
  where d.id = 'c1750000-0000-4000-8000-000000000101' and p.product_id = 'c1750000-0000-4000-8000-0000000000a1' and p.price_channel = 'b2b' and r.n = 1), 'price draft is closed and points at the rule');
select ok((select (j ->> 'ok')::boolean from r where n = 2), 'price update reports approved');
select ok((select calculated_price = 200 and base_price = 200 and gst_rate = 5 and notes = 'keep me' and updated_at > now() - interval '1 day'
  from public.product_pricing_rules where id = 'c1750000-0000-4000-8000-0000000000b1'), 'price update changes the rule and keeps fields the draft omits');
select is((select before_snapshot #>> '{live_rule,calculated_price}' from public.catalogue_approval_audit
  where draft_id = 'c1750000-0000-4000-8000-000000000102' and action = 'approved'), '0', 'the audit row keeps the price that was replaced');
select is((select after_snapshot #>> '{live_rule,calculated_price}' from public.catalogue_approval_audit
  where draft_id = 'c1750000-0000-4000-8000-000000000102' and action = 'approved'), '200', 'the audit row keeps the new price');

-- MOQ
select ok((select (j ->> 'ok')::boolean and j ->> 'draft_table' = 'catalogue_moq_drafts' from r where n = 3), 'MOQ create reports approved');
select ok((select moq_applicable and moq_value = 12 and moq_uom = 'box' and increment_value = 12 and increment_uom = 'box' and min_carton_qty = 12
  from public.product_moq_rules where product_id = 'c1750000-0000-4000-8000-0000000000a1' and channel = 'b2b'), 'MOQ create writes the rule');
select ok((select moq_value = 3 and increment_value = 1 and min_carton_qty is null from public.product_moq_rules where id = 'c1750000-0000-4000-8000-0000000000c1'), 'MOQ update changes the rule');
select is((select status from public.catalogue_moq_drafts where id = 'c1750000-0000-4000-8000-000000000202'), 'approved', 'MOQ draft is closed');
select is((select count(*)::int from public.catalogue_approval_audit where draft_table = 'catalogue_moq_drafts' and action = 'approved' and draft_id::text like 'c1750000%'), 2, 'each MOQ approval is audited once');

-- Refusals: nothing is written and the draft stays pending.
set local role authenticated;
select throws_ok($$select public.approve_catalogue_pricing_draft('c1750000-0000-4000-8000-000000000101')$$, 'P0001', null, 'an approved price draft cannot be approved twice');
select throws_ok($$select public.approve_catalogue_pricing_draft('c1750000-0000-4000-8000-000000000103')$$, '23505', null, 'price create refuses to overwrite an existing channel');
select throws_ok($$select public.approve_catalogue_pricing_draft('c1750000-0000-4000-8000-000000000104')$$, '22023', null, 'a zero price is refused');
select throws_ok($$select public.approve_catalogue_pricing_draft('c1750000-0000-4000-8000-000000000105')$$, '22023', null, 'a B2B price without a GST rate is refused');
select throws_ok($$select public.approve_catalogue_pricing_draft('c1750000-0000-4000-8000-000000000106')$$, '40001', null, 'a price draft older than the live rule is refused');
select throws_ok($$select public.approve_catalogue_pricing_draft('c1750000-0000-4000-8000-000000000107')$$, '22023', null, 'a price draft for another product is refused');
select throws_ok($$select public.approve_catalogue_pricing_draft('c1750000-0000-4000-8000-000000000110')$$, '22023', null, 'a fixed price that differs from its base price is refused');
select throws_ok($$select public.approve_catalogue_pricing_draft('c1750000-0000-4000-8000-000000000111')$$, '22023', null, 'a price that ends before it starts is refused');
select throws_ok($$select public.approve_catalogue_pricing_draft('c1750000-0000-4000-8000-000000000112')$$, '22023', null, 'a price draft with another scope is refused');
select throws_ok($$select public.approve_catalogue_pricing_draft('c1750000-0000-4000-8000-000000000199')$$, 'P0001', null, 'a missing price draft is refused');
select throws_ok($$select public.approve_catalogue_moq_draft('c1750000-0000-4000-8000-000000000203')$$, '23505', null, 'MOQ create refuses to add a second rule for the channel');
select throws_ok($$select public.approve_catalogue_moq_draft('c1750000-0000-4000-8000-000000000204')$$, '22023', null, 'a zero MOQ is refused');
select throws_ok($$select public.approve_catalogue_moq_draft('c1750000-0000-4000-8000-000000000205')$$, '22023', null, 'a negative carton quantity is refused');
select throws_ok($$select public.approve_catalogue_moq_draft('c1750000-0000-4000-8000-000000000207')$$, '22023', null, 'an MOQ whose steps can never fill the carton is refused');
select throws_ok($$select public.approve_catalogue_moq_draft('c1750000-0000-4000-8000-000000000208')$$, '22023', null, 'the product step is checked when the draft has none');
select throws_ok($$select public.approve_catalogue_moq_draft('c1750000-0000-4000-8000-000000000209')$$, '22023', null, 'a B2B MOQ for one customer type is refused');
select throws_ok($$select public.approve_catalogue_moq_draft('c1750000-0000-4000-8000-000000000212')$$, '40001', null, 'a draft submitted while another approval was running is refused');
reset role;
select is((select count(*)::int from public.catalogue_pricing_drafts where id::text like 'c1750000%' and status = 'pending_approval'), 10, 'refused price drafts stay pending');
select is((select count(*)::int from public.product_moq_rules where product_id::text like 'c1750000%'), 2, 'refused MOQ drafts write no rule');
select is((select calculated_price from public.product_pricing_rules where id = 'c1750000-0000-4000-8000-0000000000b2'), 11::numeric, 'refused price drafts leave the live price alone');

set local role authenticated;
select lives_ok($$select public.approve_catalogue_moq_draft('c1750000-0000-4000-8000-000000000210')$$, 'a customer type is still allowed on other channels');
select lives_ok($$select public.approve_catalogue_moq_draft('c1750000-0000-4000-8000-000000000211')$$, 'an MOQ that fits the product step is approved');
reset role;
select ok((select increment_value is null and moq_value = 6 from public.product_moq_rules where product_id = 'c1750000-0000-4000-8000-0000000000a3' and channel = 'b2b'), 'the product step is not copied into the rule');

-- Quotation based prices carry no amount; deletes remove only the named rule.
set local role authenticated;
select lives_ok($$select public.approve_catalogue_pricing_draft('c1750000-0000-4000-8000-000000000109')$$, 'a quotation based price is approved');
select lives_ok($$select public.approve_catalogue_pricing_draft('c1750000-0000-4000-8000-000000000108')$$, 'a price delete request is approved');
select lives_ok($$select public.approve_catalogue_moq_draft('c1750000-0000-4000-8000-000000000206')$$, 'an MOQ delete request is approved');
reset role;
select ok((select base_price is null and calculated_price is null and price_type = 'quotation_based' from public.product_pricing_rules
  where product_id = 'c1750000-0000-4000-8000-0000000000a1' and price_channel = 'horeca'), 'quotation based rule stores no amount');
select ok(not exists (select 1 from public.product_pricing_rules where id = 'c1750000-0000-4000-8000-0000000000b2')
  and exists (select 1 from public.product_pricing_rules where id = 'c1750000-0000-4000-8000-0000000000b1'), 'price delete removes only the named rule');
select ok(not exists (select 1 from public.product_moq_rules where id = 'c1750000-0000-4000-8000-0000000000c1'), 'MOQ delete removes the named rule');
select is((select before_snapshot #>> '{live_rule,calculated_price}' from public.catalogue_approval_audit
  where draft_id = 'c1750000-0000-4000-8000-000000000108' and action = 'approved'), '11', 'the audit row keeps the deleted price');

-- The approved rules are what the buyer price and order checks read.
select ok(public.customer_validate_order_quantity_v1(24, m.moq_value, m.increment_value, m.min_carton_qty)
  and not public.customer_validate_order_quantity_v1(13, m.moq_value, m.increment_value, m.min_carton_qty), 'an approved full-carton rule accepts 24 and refuses 13')
  from public.product_moq_rules m where m.product_id = 'c1750000-0000-4000-8000-0000000000a1' and m.channel = 'b2b';

select * from finish();
rollback;
