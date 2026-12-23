-- Runs the parser draft RPC, which the source-text contracts for
-- 20261223140200 and 20261223140300 do not do.

begin;
select plan(9);

set local session_replication_role = replica;
insert into public.companies(id, business_name, status)
values ('c0320000-0000-4000-8000-000000000001', 'C03 Parser Draft Co', 'active');
insert into public.products(id, sku, product_name, name, category, hsn_code, is_active)
values ('c0320000-0000-4000-8000-000000000002', 'C03-DRAFT', 'C03 Draft', 'C03 Draft', 'Bulk', '19059090', true);
set local session_replication_role = default;

create temp table c03_draft(call text primary key, result jsonb);
grant all on c03_draft to service_role;

set local role service_role;

select lives_ok($$
  insert into c03_draft values ('first', public.admin_create_parser_order_draft_atomic_v1(
    'c0320000-0000-4000-8000-000000000001', 'wamid.c03-draft', 'draft', 'standard',
    'c03-draft-token-1', 2, 0.9, false, false, null,
    '[{"product_id":"c0320000-0000-4000-8000-000000000002","quantity":2,"weight_kg":2}]'::jsonb))
$$, 'service_role creates a parser draft');

select lives_ok($$
  insert into c03_draft values ('replay', public.admin_create_parser_order_draft_atomic_v1(
    'c0320000-0000-4000-8000-000000000001', 'wamid.c03-draft', 'draft', 'standard',
    'c03-draft-token-2', 2, 0.9, false, false, null,
    '[{"product_id":"c0320000-0000-4000-8000-000000000002","quantity":2,"weight_kg":2}]'::jsonb))
$$, 'the same WAMID can be replayed');

select throws_ok($$
  select public.admin_create_parser_order_draft_atomic_v1(
    'c0320000-0000-4000-8000-000000000001', 'wamid.c03-bad-item', 'draft', 'standard',
    'c03-draft-token-3', 2, 0.9, false, false, null, '[{"quantity":2}]'::jsonb)
$$, '22023', 'ADMIN_PARSER_DRAFT_ITEM_PRODUCT_REQUIRED', 'a line without a product is refused');

reset role;

select is(
  (select result->>'order_id' from c03_draft where call = 'replay'),
  (select result->>'order_id' from c03_draft where call = 'first'),
  'the replay returns the first order');
select ok(
  (select (result->>'deduped')::boolean from c03_draft where call = 'replay')
  and not (select (result->>'deduped')::boolean from c03_draft where call = 'first'),
  'only the replay is reported as deduped');
select results_eq(
  $$select order_origin, order_number is not null from public.orders where wamid = 'wamid.c03-draft'$$,
  $$values ('MANUAL'::text, true)$$,
  'one order exists, with a governed origin and a sales order number');
select is(
  (select count(*)::integer from public.order_items i join public.orders o on o.id = i.order_id
    where o.wamid = 'wamid.c03-draft'),
  1, 'the replay adds no second line');
select is(
  (select count(*)::integer from public.orders where wamid = 'wamid.c03-bad-item'),
  0, 'a refused line leaves no order behind');
select is(
  (select count(*)::integer from public.sales_order_creation_scopes
    where backend_pid = pg_backend_pid() and transaction_id = txid_current()),
  0, 'the order creation scope is closed again');

select * from finish();
rollback;
