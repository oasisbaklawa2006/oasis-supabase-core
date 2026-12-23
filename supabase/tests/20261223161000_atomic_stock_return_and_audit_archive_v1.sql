-- Contract for migration 20261223161000: stock adjustment, return settlement and
-- audit archive each save everything or nothing, and a retry never applies twice.
begin;
select plan(49);

insert into auth.users (id, email)
select ('c1610000-0000-4000-8000-00000000000' || n)::uuid, 'atomic-' || n || '@example.invalid'
from generate_series(1, 4) n;
insert into public.users (id, email, role, is_active)
select ('c1610000-0000-4000-8000-00000000000' || n)::uuid, 'atomic-' || n || '@example.invalid', r, true
from (values (1, 'ADMIN'), (2, 'FINANCE_EXEC'), (3, 'STORE_INCHARGE'), (4, 'b2b_buyer')) v(n, r);

insert into public.products (id, name, sku, category, hsn_code, base_price) values
  ('c1610000-0000-4000-8000-0000000000a1', 'Atomic one', 'ATOMIC-1', 'Ready packs', '19059090', 100),
  ('c1610000-0000-4000-8000-0000000000a2', 'Atomic two', 'ATOMIC-2', 'Ready packs', '19059090', 100),
  ('c1610000-0000-4000-8000-0000000000a3', 'Atomic three', 'ATOMIC-3', 'Ready packs', '19059090', 100);
insert into public.factory_inventory (product_id, quantity) values
  ('c1610000-0000-4000-8000-0000000000a1', 10),
  ('c1610000-0000-4000-8000-0000000000a3', 1), ('c1610000-0000-4000-8000-0000000000a3', 2);

insert into public.companies (id, business_name, wallet_balance) values
  ('c1610000-0000-4000-8000-0000000000c1', 'Atomic fixture', 0);
insert into public.orders (id, company_id, status, order_origin, tracking_token) values
  ('c1610000-0000-4000-8000-0000000000d1', 'c1610000-0000-4000-8000-0000000000c1', 'draft', 'MANUAL', md5(random()::text)),
  ('c1610000-0000-4000-8000-0000000000d2', 'c1610000-0000-4000-8000-0000000000c1', 'draft', 'MANUAL', md5(random()::text));
insert into public.sales_order_commercial_versions
  (id, order_id, version_number, source_channel, commercial_snapshot, snapshot_fingerprint, sales_order_value,
   advance_required, change_reason, correlation_id, idempotency_key)
values ('c1610000-0000-4000-8000-0000000000e1', 'c1610000-0000-4000-8000-0000000000d1', 1, 'TEST', '{}', 'atomic', 500,
   0, 'fixture', 'atomic-v', 'atomic-v');
insert into public.sales_order_proforma_invoices
  (id, order_id, commercial_version_id, commercial_version_number, frozen_commercial_snapshot,
   frozen_snapshot_fingerprint, status, reason, source, correlation_id, idempotency_key)
values ('c1610000-0000-4000-8000-0000000000e2', 'c1610000-0000-4000-8000-0000000000d1',
   'c1610000-0000-4000-8000-0000000000e1', 1, '{}', 'atomic', 'READY_FOR_ISSUE', 'fixture', 'TEST', 'atomic-pi', 'atomic-pi');
insert into public.order_returns (id, order_id, product_id, quantity_returned) values
  ('c1610000-0000-4000-8000-0000000000f1', 'c1610000-0000-4000-8000-0000000000d1', 'c1610000-0000-4000-8000-0000000000a1', 3),
  ('c1610000-0000-4000-8000-0000000000f2', 'c1610000-0000-4000-8000-0000000000d2', 'c1610000-0000-4000-8000-0000000000a1', 1),
  ('c1610000-0000-4000-8000-0000000000f6', 'c1610000-0000-4000-8000-0000000000d1', 'c1610000-0000-4000-8000-0000000000a1', 1);
insert into public.inward_material_advice (id, company_id, status, expected_value) values
  ('c1610000-0000-4000-8000-0000000000f3', 'c1610000-0000-4000-8000-0000000000c1', 'at_gate', 200),
  ('c1610000-0000-4000-8000-0000000000f4', 'c1610000-0000-4000-8000-0000000000c1', 'expected', 200),
  ('c1610000-0000-4000-8000-0000000000f5', 'c1610000-0000-4000-8000-0000000000c1', 'at_gate', 200);

create function pg_temp.act_as(n int, aal text default 'aal2') returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object(
    'sub', 'c1610000-0000-4000-8000-00000000000' || n, 'role', 'authenticated', 'aal', aal)::text, true);
  select set_config('request.jwt.claim.sub', 'c1610000-0000-4000-8000-00000000000' || n, true);
  select set_config('request.jwt.claim.role', 'authenticated', true);
$$;
create function pg_temp.adjust(p int, kind text, qty numeric, k int) returns jsonb language sql as $$
  select public.adjust_factory_stock_v1(('c1610000-0000-4000-8000-0000000000a' || p)::uuid, kind, qty,
    ('c1610000-0000-4000-8000-0000000001' || lpad(k::text, 2, '0'))::uuid) $$;
create function pg_temp.stock(p int) returns numeric language sql as $$
  select sum(quantity) from public.factory_inventory where product_id = ('c1610000-0000-4000-8000-0000000000a' || p)::uuid $$;
create function pg_temp.settle(n int, amount numeric) returns jsonb language sql as $$
  select public.settle_order_return_v1(('c1610000-0000-4000-8000-0000000000f' || n)::uuid, amount) $$;
create function pg_temp.balance() returns numeric language sql security definer as $$
  select wallet_balance from public.companies where id = 'c1610000-0000-4000-8000-0000000000c1' $$;
grant execute on all functions in schema pg_temp to authenticated;

select ok(
  not has_function_privilege('anon', 'public.adjust_factory_stock_v1(uuid,text,numeric,uuid,text)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.settle_order_return_v1(uuid,numeric)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.settle_inward_advice_v1(uuid,numeric,text,text)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.archive_audit_logs_v1(integer)', 'EXECUTE'),
  'anon cannot call any of the functions');

-- Stock ------------------------------------------------------------------------
set local role authenticated;
select pg_temp.act_as(3, 'aal1');
select is(pg_temp.adjust(1, 'excess_production', 5, 1)->>'new_quantity', '15', 'stock is increased from the live quantity');
select is(pg_temp.stock(1), 15::numeric, 'quantity is saved');
select is((select row(quantity, previous_quantity, new_quantity, actor_id)::text from public.inventory_adjustments
  where idempotency_key = 'c1610000-0000-4000-8000-000000000101'),
  '(5,10,15,c1610000-0000-4000-8000-000000000003)', 'adjustment record is saved with it');
select is(pg_temp.adjust(1, 'excess_production', 5, 1)->>'already_applied', 'true', 'a retry reports the first result');
select is(pg_temp.stock(1), 15::numeric, 'a retry does not add the stock twice');
select throws_ok($$ select pg_temp.adjust(1, 'excess_production', 6, 1) $$, '23505', 'STOCK_ADJUST_IDEMPOTENCY_CONFLICT', 'a key cannot be reused for another amount');
select throws_ok($$ select pg_temp.adjust(2, 'excess_production', 5, 1) $$, '23505', 'STOCK_ADJUST_IDEMPOTENCY_CONFLICT', 'a key cannot be reused for another product');
select is(pg_temp.adjust(2, 'manual_correction', 2.5, 2)->>'previous_quantity', '0', 'a product with no stock row starts at zero');
select is(pg_temp.stock(2), 2.5, 'the first stock row is created');
select throws_ok($$ select pg_temp.adjust(1, 'wastage', 1, 3) $$, '22023', 'STOCK_ADJUST_TYPE_NOT_ALLOWED', 'wastage is refused here');
select throws_ok($$ select pg_temp.adjust(1, 'excess_production', 0, 3) $$, '22023', 'STOCK_ADJUST_QUANTITY_INVALID', 'zero is refused');
select throws_ok($$ select pg_temp.adjust(1, 'excess_production', 'NaN', 3) $$, '22023', 'STOCK_ADJUST_QUANTITY_INVALID', 'NaN is refused');
select throws_ok($$ select pg_temp.adjust(9, 'excess_production', 1, 3) $$, 'P0002', 'PRODUCT_NOT_FOUND', 'an unknown product is refused');
select throws_ok($$ select pg_temp.adjust(3, 'excess_production', 1, 3) $$, '55000', 'STOCK_ROWS_DUPLICATED_FOR_PRODUCT', 'duplicate stock rows are not guessed at');
select pg_temp.act_as(4);
select throws_ok($$ select pg_temp.adjust(1, 'excess_production', 1, 4) $$, '42501', 'STOCK_ADJUST_STAFF_REQUIRED', 'buyers cannot adjust stock');
reset role;
select is((select count(*)::int from public.audit_logs where action_type = 'stock_adjusted'), 2, 'one audit entry per applied adjustment');

-- Return settlement -------------------------------------------------------------
set local role authenticated;
select pg_temp.act_as(3);
select throws_ok($$ select pg_temp.settle(1, 250) $$, '42501', null, 'non-finance staff cannot credit a return');
select pg_temp.act_as(2, 'aal1');
select throws_ok($$ select pg_temp.settle(1, 250) $$, '42501', 'CREDIT_AAL2_REQUIRED', 'step-up sign-in is still required');
select pg_temp.act_as(2);
select throws_ok($$ select pg_temp.settle(1, 0) $$, '22023', 'RETURN_CREDIT_AMOUNT_INVALID', 'zero credit is refused');
select throws_ok($$ select pg_temp.settle(1, 1.005) $$, '22023', 'RETURN_CREDIT_AMOUNT_INVALID', 'fractions of a paisa are refused');
select throws_ok($$ select pg_temp.settle(2, 50) $$, '55000', 'RETURN_SINGLE_ACTIVE_PI_REQUIRED', 'an order without one active PI is refused');
select is(pg_temp.balance(), 0::numeric, 'no refused call moved money');
select is(pg_temp.settle(1, 250)->>'status', 'credited', 'a return is credited');
select is(pg_temp.balance(), 250::numeric, 'the wallet is credited');
select is((select row(status, original_value, final_credit_value, loss_amount, admin_approval)::text
  from public.order_returns where id = 'c1610000-0000-4000-8000-0000000000f1'), '(credited,300,250,50,t)', 'the return is closed with it');
select is(pg_temp.settle(1, 250)->>'already_applied', 'true', 'a retry reports the credit as done');
select throws_ok($$ select pg_temp.settle(1, 200) $$, '23505', 'RETURN_ALREADY_CREDITED_DIFFERENT_AMOUNT', 'a different amount is refused');
select is(pg_temp.balance(), 250::numeric, 'retries do not credit twice');

-- A credit already made by Central's current path is closed, not repeated.
select lives_ok($$ select public.record_wallet_entry_v1('c1610000-0000-4000-8000-0000000000c1', 'credit', 40, 'INR',
  'c1610000-0000-4000-8000-0000000000d1', 'c1610000-0000-4000-8000-0000000000e2', 'c1610000-0000-4000-8000-0000000000e1',
  'CENTRAL_FINANCE', 'order-return:c1610000-0000-4000-8000-0000000000f6', 'Approved order return wallet credit',
  'central-corr', 'central-key', 'c1610000-0000-4000-8000-000000000002') $$, 'fixture: a credit made by the old path');
select is(pg_temp.settle(6, 40)->>'status', 'credited', 'a return credited by the old path can be closed');
select is(pg_temp.balance(), 290::numeric, 'closing it does not credit it again');

select throws_ok($$ select public.settle_inward_advice_v1('c1610000-0000-4000-8000-0000000000f3', 150, 'Manufacturing Defect') $$,
  '22023', 'RETURN_FAULT_DEPARTMENT_REQUIRED', 'a manufacturing defect needs a department');
select throws_ok($$ select public.settle_inward_advice_v1('c1610000-0000-4000-8000-0000000000f4', 150, 'Sales Error') $$,
  '55000', 'RETURN_NOT_AT_GATE', 'goods not at the gate cannot be settled');
select is(public.settle_inward_advice_v1('c1610000-0000-4000-8000-0000000000f3', 150, 'Sales Error')->>'wallet_balance', '440', 'an inward return is settled');
select is(public.settle_inward_advice_v1('c1610000-0000-4000-8000-0000000000f3', 150, 'Sales Error')->>'already_applied', 'true', 'its retry is harmless');
select is(public.settle_inward_advice_v1('c1610000-0000-4000-8000-0000000000f5', 0, 'Logistics Damage')->>'status', 'settled', 'a zero settlement closes the return');
select is(pg_temp.balance(), 440::numeric, 'and credits nothing');

-- If the return cannot be saved, the wallet credit is undone too.
reset role;
create function pg_temp.refuse() returns trigger language plpgsql as $$ begin raise exception 'forced failure'; end $$;
insert into public.inward_material_advice (id, company_id, status, expected_value) values
  ('c1610000-0000-4000-8000-0000000000f7', 'c1610000-0000-4000-8000-0000000000c1', 'at_gate', 10);
create trigger force_failure before update on public.inward_material_advice for each row execute function pg_temp.refuse();
select throws_ok($$ select public.settle_inward_advice_v1('c1610000-0000-4000-8000-0000000000f7', 10, 'Sales Error') $$,
  'P0001', 'forced failure', 'a failed save raises');
select is(pg_temp.balance(), 440::numeric, 'and leaves the wallet untouched');

-- Audit archive -----------------------------------------------------------------
insert into public.audit_logs (id, action_type, module_name, new_value, created_at) values
  ('c1610000-0000-4000-8000-000000000201', 'old_one', 'test', '{"a":1}', now() - interval '200 days'),
  ('c1610000-0000-4000-8000-000000000202', 'old_two', null, null, now() - interval '91 days'),
  ('c1610000-0000-4000-8000-000000000203', 'recent', 'test', null, now() - interval '89 days');
select throws_ok($$ delete from public.audit_logs where id = 'c1610000-0000-4000-8000-000000000201' $$,
  'P0001', 'audit_logs are append-only (DELETE)', 'an entry with no archived copy cannot be deleted');
set local role authenticated;
select pg_temp.act_as(3);
select throws_ok($$ select public.archive_audit_logs_v1() $$, '42501', 'AUDIT_ARCHIVE_ADMIN_REQUIRED', 'only admins archive');
select throws_ok($$ insert into public.archive_logs (action_type) values ('forged') $$, '42501', null, 'staff cannot write archive rows directly');
select pg_temp.act_as(1);
select is(public.archive_audit_logs_v1(1)->>'remaining', '1', 'a batch reports what is left');
select is(public.archive_audit_logs_v1()->>'archived', '1', 'the next call archives the rest');
select is((select array_agg(action_type order by action_type) from public.archive_logs where id::text like 'c1610000%'),
  array['old_one', 'old_two'], 'old entries are in the archive');
select is((select array_agg(action_type) from public.audit_logs where id::text like 'c1610000%'),
  array['recent'], 'and gone from the live log; recent entries stay');
reset role;
select throws_ok($$ delete from public.archive_logs where id = 'c1610000-0000-4000-8000-000000000201' $$,
  'P0001', 'archive_logs are append-only (DELETE)', 'archived entries cannot be deleted');
select throws_ok($$ update public.audit_logs set reason = 'x' where id = 'c1610000-0000-4000-8000-000000000203' $$,
  'P0001', 'audit_logs are append-only (UPDATE)', 'live entries still cannot be changed');

select * from finish();
rollback;
