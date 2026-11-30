-- Contract for 20261128000000_r1_p0_erp_rls_write_lockdown_v1.sql
-- R1 / P0: buyers and other non-staff authenticated users must not write ERP
-- finance/stock ledgers. Internal staff keep write; TV kiosks keep stock reads.
-- Entire test transaction rolls back.
begin;
select plan(23);

-- Returns true only when the statement is rejected with insufficient_privilege
-- (RLS WITH CHECK violation or missing privilege). Any other outcome is false.
create function pg_temp.rls_denied(q text) returns boolean
language plpgsql as $$
begin
  execute q;
  return false;
exception
  when insufficient_privilege then return true;
  when others then return false;
end;
$$;
grant execute on function pg_temp.rls_denied(text) to public;

insert into public.users (id, role) values
  ('a1280000-0000-0000-0000-000000000001', 'B2B_BUYER'),
  ('a1280000-0000-0000-0000-000000000002', 'SALES_EXECUTIVE'),
  ('a1280000-0000-0000-0000-000000000003', 'FINANCE_EXEC'),
  ('a1280000-0000-0000-0000-000000000004', 'TV_DISPLAY'),
  ('a1280000-0000-0000-0000-000000000005', 'FINANCE_EXEC'),
  ('a1280000-0000-0000-0000-000000000006', 'FINANCE_EXEC');
update public.users set is_active = false where id = 'a1280000-0000-0000-0000-000000000006';

-- ---------------------------------------------------------------- catalogue
select is(
  (select count(*)::int from pg_catalog.pg_policies
    where schemaname = 'public'
      and tablename = any (array[
        'invoices','store_requisitions','store_requisition_items','inventory_items',
        'inventory_adjustments','stock_logs','archive_logs','daily_production_logs',
        'freight_ledger','inward_material_advice','inward_material_items',
        'order_attachments','order_returns'])
      and cmd in ('INSERT', 'UPDATE', 'DELETE', 'ALL')
      and (coalesce(qual, '') = 'true' or coalesce(with_check, '') = 'true'
        or coalesce(qual, '') like '%auth.role()%' or coalesce(with_check, '') like '%auth.role()%')),
  0,
  'no ERP write policy is open to every authenticated caller');

select is(
  (select count(*)::int from pg_catalog.pg_policies
    where schemaname = 'public'
      and tablename = any (array[
        'invoices','store_requisitions','store_requisition_items','inventory_items',
        'inventory_adjustments','stock_logs','daily_production_logs','freight_ledger',
        'inward_material_items','order_attachments','order_returns'])
      and cmd in ('SELECT', 'ALL')
      and (coalesce(qual, '') = 'true' or coalesce(qual, '') like '%auth.role()%')),
  0,
  'no restricted ERP read policy is open to every authenticated caller');

select ok(
  not has_function_privilege('anon', 'public.recalculate_erp_order_financials()', 'EXECUTE'),
  'anon cannot execute the order-financials trigger function');
select ok(
  not has_function_privilege('anon', 'public.is_tv_display_role_v1(uuid)', 'EXECUTE')
  and has_function_privilege('authenticated', 'public.is_tv_display_role_v1(uuid)', 'EXECUTE'),
  'TV helper is authenticated-only');

-- ----------------------------------------------------- buyer: all writes denied
set local role authenticated;
set local request.jwt.claim.role = 'authenticated';
set local request.jwt.claim.sub = 'a1280000-0000-0000-0000-000000000001';

select ok(pg_temp.rls_denied('insert into public.invoices default values'), 'buyer cannot insert invoices');
select ok(pg_temp.rls_denied('insert into public.store_requisitions default values'), 'buyer cannot insert store_requisitions');
select ok(pg_temp.rls_denied('insert into public.store_requisition_items default values'), 'buyer cannot insert store_requisition_items');
select ok(pg_temp.rls_denied('insert into public.inventory_items default values'), 'buyer cannot insert inventory_items');
select ok(pg_temp.rls_denied('insert into public.inventory_adjustments default values'), 'buyer cannot insert inventory_adjustments');
select ok(pg_temp.rls_denied('insert into public.stock_logs default values'), 'buyer cannot insert stock_logs');
select ok(pg_temp.rls_denied('insert into public.archive_logs default values'), 'buyer cannot insert archive_logs');
select ok(pg_temp.rls_denied('insert into public.daily_production_logs default values'), 'buyer cannot insert daily_production_logs');
select ok(pg_temp.rls_denied('insert into public.freight_ledger default values'), 'buyer cannot insert freight_ledger');
select ok(pg_temp.rls_denied('insert into public.inward_material_advice default values'), 'buyer cannot insert inward_material_advice');
select ok(pg_temp.rls_denied('insert into public.inward_material_items default values'), 'buyer cannot insert inward_material_items');
select ok(pg_temp.rls_denied('insert into public.order_attachments default values'), 'buyer cannot insert order_attachments');
select ok(pg_temp.rls_denied('insert into public.order_returns default values'), 'buyer cannot insert order_returns');

-- --------------------------------------------- TV kiosk: still read, never write
set local request.jwt.claim.sub = 'a1280000-0000-0000-0000-000000000004';
select ok(pg_temp.rls_denied('insert into public.stock_logs default values'), 'TV kiosk cannot insert stock_logs');

-- ------------------------------------------- staff: write is not RLS-rejected
-- (a NOT NULL/constraint error proves RLS WITH CHECK passed first)
set local request.jwt.claim.sub = 'a1280000-0000-0000-0000-000000000002';
select ok(not pg_temp.rls_denied('insert into public.stock_logs default values'), 'internal staff passes stock_logs RLS');
select ok(not pg_temp.rls_denied('insert into public.order_returns default values'), 'internal staff passes order_returns RLS');

-- ------------------------------------------- invoices: active finance only
set local request.jwt.claim.sub = 'a1280000-0000-0000-0000-000000000005';
select ok(not pg_temp.rls_denied('insert into public.invoices default values'), 'active finance user passes invoices RLS');

set local request.jwt.claim.sub = 'a1280000-0000-0000-0000-000000000006';
select ok(pg_temp.rls_denied('insert into public.invoices default values'), 'deactivated finance user cannot insert invoices');

select ok(
  not exists (select 1 from pg_catalog.pg_policies
    where schemaname = 'public' and tablename = 'invoices'
      and coalesce(qual, '') not like '%is_active%'),
  'every invoices policy requires an active account');

reset role;
select * from finish();
rollback;
