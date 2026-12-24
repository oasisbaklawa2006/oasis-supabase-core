-- Contract for migration 20261224100200: staff can amend, cancel, substitute, prioritise and reassign an order,
-- and only while nothing downstream depends on it.
begin;
select plan(42);
create function pg_temp.id(n int) returns uuid language sql immutable as $$ select ('d2000000-0000-4000-8000-0000000000' || lpad(n::text, 2, '0'))::uuid $$;
create function pg_temp.act_as(n int) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', pg_temp.id(n), 'role', 'authenticated')::text, true);
  select set_config('request.jwt.claim.sub', pg_temp.id(n)::text, true) $$;
create function pg_temp.ver(o int) returns uuid language sql stable security definer as $$
  select id from public.sales_order_commercial_versions where order_id = pg_temp.id(o) order by version_number desc limit 1 $$;
create function pg_temp.cancel(o int, k text, st text default 'submitted') returns jsonb language sql as $$
  select public.request_order_cancellation_v1(pg_temp.id(o), pg_temp.ver(o), st, 'Customer asked', 'evidence', 'CENTRAL', null, 'corr-' || k, 'cancel-key-' || k, auth.uid()) $$;
create function pg_temp.amend(o int, lines jsonb, k text, v uuid default null) returns jsonb language sql as $$
  select public.request_order_amendment_v1(pg_temp.id(o), coalesce(v, pg_temp.ver(o)), 'submitted', 'Customer asked', 'evidence', lines, 'CENTRAL', null, 'corr-' || k, 'amend-key-' || k, auth.uid()) $$;
create function pg_temp.sub(o int, item int, prod int, q numeric, ok text, k text) returns jsonb language sql as $$
  select public.request_order_substitution_v1(pg_temp.id(o), pg_temp.ver(o), 'submitted', pg_temp.id(item), pg_temp.id(prod), q, 'Out of stock', 'evidence', ok, 'CENTRAL', null, 'corr-' || k, 'sub-key-' || k, auth.uid()) $$;
grant execute on all functions in schema pg_temp to authenticated;

set local session_replication_role = replica;
insert into auth.users (id, email) select pg_temp.id(n), 'change-' || n || '@example.invalid' from generate_series(1, 5) n;
insert into public.users (id, email, role, is_active) values (pg_temp.id(1), 'change-1@example.invalid', 'operations_manager', true),
  (pg_temp.id(2), 'change-2@example.invalid', 'SALES_EXECUTIVE', true), (pg_temp.id(3), 'change-3@example.invalid', 'PACKING_SUPERVISOR', true),
  (pg_temp.id(4), 'change-4@example.invalid', 'b2b_buyer', true), (pg_temp.id(5), 'change-5@example.invalid', 'ADMIN', true);
insert into public.companies (id, business_name, status, account_manager_id) values (pg_temp.id(50), 'Change Co', 'active', pg_temp.id(2)), (pg_temp.id(51), 'Not Mine Co', 'active', null);
insert into public.products (id, sku, product_name, name, category, hsn_code, is_active, visible_in_catalog, is_catalogue_ready, moq_value, increment_value, base_price, price_b2b)
  select pg_temp.id(n), 'CHG-' || n, 'Change ' || n, 'Change ' || n, 'Bakery', '19059090', true, true, true, 1, 1, 100, 100 from generate_series(20, 22) n;
insert into public.product_pricing_rules (product_id, price_channel, approval_status, base_price, calculated_price, currency, uom, gst_rate, tax_inclusive)
  select pg_temp.id(n), 'b2b', 'approved', 100, 100, 'INR', 'kg', 0, false from generate_series(20, 22) n;
insert into public.product_moq_rules (product_id, channel, moq_applicable, moq_value, increment_value, min_carton_qty)
  select pg_temp.id(n), 'b2b', true, 1, 1, 1 from generate_series(20, 22) n;
insert into public.orders (id, company_id, status, order_origin, order_number, tracking_token, sales_order_value, advance_paid)
  select pg_temp.id(n), pg_temp.id(case when n = 74 then 51 else 50 end), 'submitted', case when n = 73 then 'LEGACY_ERP' else 'MANUAL' end,
    'SO-CHG-' || n, 'chg-token-' || n, 1000, case when n = 72 then 500 else 0 end from generate_series(70, 75) n;
insert into public.order_items (id, order_id, product_id, quantity) values (pg_temp.id(80), pg_temp.id(70), pg_temp.id(20), 5), (pg_temp.id(81), pg_temp.id(70), pg_temp.id(21), 5),
  (pg_temp.id(82), pg_temp.id(71), pg_temp.id(20), 5), (pg_temp.id(83), pg_temp.id(75), pg_temp.id(20), 5);
update public.orders set sales_order_value = 500 where id in (pg_temp.id(71), pg_temp.id(75));
update public.orders set advance_required = public.calculate_sales_order_advance_v1(sales_order_value) where company_id in (pg_temp.id(50), pg_temp.id(51));
set local session_replication_role = default;
select public.create_sales_order_commercial_version_v1(pg_temp.id(n), 'first', 'c', 'chg-v1-' || n, pg_temp.id(1)) from (values (70), (71), (75)) v(n);

select ok(not has_function_privilege('anon', 'public.request_order_cancellation_v1(uuid,uuid,text,text,text,text,text,text,text,uuid)', 'EXECUTE'), 'anon cannot cancel');
select ok(not has_function_privilege('authenticated', 'public.finish_order_change_v1(text,uuid,jsonb,jsonb,text,text,text,text,text,text,text)', 'EXECUTE'), 'the audit writer is internal');
select ok(not has_table_privilege('authenticated', 'public.order_change_events', 'INSERT'), 'audit rows cannot be written directly');

set local role authenticated;
select pg_temp.act_as(4);
select throws_ok($$ select public.get_order_amendment_facts_v1(pg_temp.id(70)) $$, '42501', 'ORDER_CHANGE_ROLE_REQUIRED', 'a buyer cannot read the facts');
select pg_temp.act_as(3);
select is((public.get_order_amendment_facts_v1(pg_temp.id(70)) ->> 'amendment_allowed')::boolean, false, 'packing staff are told they may not amend');
select throws_ok($$ select pg_temp.cancel(70, 'a') $$, '42501', 'ORDER_CHANGE_ROLE_REQUIRED', 'packing staff cannot cancel');
select pg_temp.act_as(2);
select is((public.get_order_amendment_facts_v1(pg_temp.id(70)) ->> 'cancellation_allowed')::boolean, false, 'sales may not cancel');
select throws_ok($$ select public.get_order_amendment_facts_v1(pg_temp.id(74)) $$, 'P0002', 'ORDER_NOT_FOUND', 'sales see only their own customers');
select is(pg_temp.amend(70, jsonb_build_array(jsonb_build_object('order_item_id', pg_temp.id(80), 'new_quantity', 8)), 'a') ->> 'ok', 'true', 'sales amend a quantity');
reset role;
select is((select quantity from public.order_items where id = pg_temp.id(80)), 8::numeric, 'the quantity changed');
select is((select row(sales_order_value, commercial_current_version)::text from public.orders where id = pg_temp.id(70)), '(1300.00,2)', 'the value and version followed');
set local role authenticated;
select pg_temp.act_as(2);
select throws_ok($$ select pg_temp.amend(70, jsonb_build_array(jsonb_build_object('order_item_id', pg_temp.id(80), 'new_quantity', 8)), 'b') $$, '22023', 'ORDER_CHANGE_NOTHING_CHANGED', 'an unchanged line is refused');
select throws_ok($$ select pg_temp.amend(70, jsonb_build_array(jsonb_build_object('order_item_id', pg_temp.id(82), 'new_quantity', 8)), 'b') $$, '22023', 'ORDER_CHANGE_LINES_INVALID', 'a line of another order is refused');
select throws_ok($$ select pg_temp.amend(70, jsonb_build_array(jsonb_build_object('order_item_id', pg_temp.id(80), 'new_quantity', 0)), 'b') $$, '22023', 'ORDER_CHANGE_LINES_INVALID', 'zero is refused');
select throws_ok($$ select pg_temp.amend(71, jsonb_build_array(jsonb_build_object('order_item_id', pg_temp.id(82), 'remove', true)), 'b') $$, '22023', 'ORDER_CHANGE_WOULD_EMPTY_ORDER', 'the last line cannot be removed');
select throws_ok($$ select pg_temp.amend(70, jsonb_build_array(jsonb_build_object('order_item_id', pg_temp.id(80), 'new_quantity', 9)), 'b', pg_temp.id(1)) $$, '40001', 'ORDER_CHANGED_SINCE_LOADED', 'a stale version is refused');
select is(pg_temp.amend(70, jsonb_build_array(jsonb_build_object('order_item_id', pg_temp.id(81), 'remove', true)), 'c') ->> 'ok', 'true', 'a line can be removed');
select throws_ok($$ select pg_temp.sub(70, 80, 22, 4, null, 'a') $$, '22023', 'ORDER_CHANGE_CUSTOMER_APPROVAL_REQUIRED', 'a substitute needs the customer to agree');
select throws_ok($$ select pg_temp.sub(70, 80, 20, 4, 'WhatsApp 24 Dec', 'a') $$, '22023', 'ORDER_CHANGE_LINES_INVALID', 'the same product is not a substitute');
select is(pg_temp.sub(70, 80, 22, 4, 'WhatsApp 24 Dec', 'a') ->> 'ok', 'true', 'a product is substituted');
reset role;
select is((select string_agg(product_id || ':' || quantity, ',') from public.order_items where order_id = pg_temp.id(70)), pg_temp.id(22) || ':4', 'only the substitute remains');

set local role authenticated;
select pg_temp.act_as(1);
select is(pg_temp.cancel(70, 'b') ->> 'pending_approval', 'true', 'the first person only asks for cancellation');
reset role;
select is((select status from public.orders where id = pg_temp.id(70)), 'submitted', 'asking changes nothing');
set local role authenticated;
select pg_temp.act_as(1);
select throws_ok($$ select pg_temp.cancel(70, 'b2') $$, '42501', 'ORDER_CANCEL_SECOND_PERSON_REQUIRED', 'the requester cannot confirm');
select is(public.get_order_amendment_facts_v1(pg_temp.id(70)) #>> '{cancellation_request,reason}', 'Customer asked', 'the request is shown');
select pg_temp.act_as(5);
select is(pg_temp.cancel(70, 'b5') ->> 'new_status', 'cancelled', 'an admin confirms');
select pg_temp.act_as(1);
select is((public.request_order_cancellation_v1(pg_temp.id(70), pg_temp.ver(70), 'submitted', 'Customer asked', 'evidence', 'CENTRAL', null, 'corr-b', 'cancel-key-b', auth.uid()) ->> 'already_applied')::boolean, true, 'a retry reports the first result');
select throws_ok($$ select public.request_order_cancellation_v1(pg_temp.id(71), pg_temp.ver(71), 'submitted', 'Customer asked', 'evidence', 'CENTRAL', null, 'corr-b', 'cancel-key-b', auth.uid()) $$, '23505', 'ORDER_CHANGE_IDEMPOTENCY_CONFLICT', 'a key cannot cancel another order');
select is(pg_temp.cancel(72, 'c') #>> '{blockers,0,code}', 'PAYMENT_RECORDED', 'a paid order is not cancelled');
select is(pg_temp.cancel(73, 'd') #>> '{blockers,0,code}', 'ORDER_IS_HISTORICAL', 'an imported order is not cancelled');
select throws_ok($$ select pg_temp.cancel(71, 'e', 'manufacturing') $$, '40001', 'ORDER_CHANGED_SINCE_LOADED', 'a status that moved is refused');

select is(public.override_order_priority_v1(pg_temp.id(71), 'panic', 'Wedding moved', 'priority-key-1') ->> 'dispatch_urgency', 'panic', 'operations raise the priority');
select throws_ok($$ select public.override_order_priority_v1(pg_temp.id(70), 'panic', 'Late', 'priority-key-2') $$, '55000', 'ORDER_NOT_ACTIVE', 'a cancelled order has no priority');
select throws_ok($$ select public.reassign_order_owner_v1(pg_temp.id(71), pg_temp.id(4), 'Cover', 'owner-key-01') $$, '22023', 'ORDER_OWNER_NOT_STAFF', 'a buyer cannot own an order');
select is(public.reassign_order_owner_v1(pg_temp.id(71), pg_temp.id(3), 'Cover', 'owner-key-01') ->> 'owner_user_id', pg_temp.id(3)::text, 'operations reassign the order');
select is((select owner_user_id from public.order_owner_assignments where order_id = pg_temp.id(71)), pg_temp.id(3), 'staff read the owner');
select is((select count(*)::int from public.order_change_events where order_id = pg_temp.id(71)), 2, 'each change leaves one audit row');
reset role;
select throws_ok($$ delete from public.order_change_events $$, '42501', 'ORDER_CHANGE_EVENT_IMMUTABLE', 'audit rows cannot be deleted');
set local session_replication_role = replica;
insert into public.production_jobs (order_item_id, product_id, department) values (pg_temp.id(83), pg_temp.id(20), 'BAKERY');
set local session_replication_role = default;
set local role authenticated;
select is(pg_temp.cancel(75, 'f') #>> '{blockers,0,code}', 'ORDER_IN_FACTORY', 'an order in the factory is not cancelled');
reset role;
select is((select status from public.orders where id = pg_temp.id(75)), 'submitted', 'a refused request changes nothing');
select ok((select bool_and(relrowsecurity) from pg_class where oid in ('public.order_change_events'::regclass, 'public.order_owner_assignments'::regclass)), 'both tables have RLS');
select ok(not has_function_privilege('authenticated', 'public.amend_sales_order_commercial_v1(uuid,integer,jsonb,text,text,text)', 'EXECUTE'), 'the amendment writer is not callable directly');
select * from finish();
rollback;
