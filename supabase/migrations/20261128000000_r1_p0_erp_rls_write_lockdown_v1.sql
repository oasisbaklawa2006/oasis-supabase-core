-- R1 / P0 — ERP write lockdown for legacy "any authenticated user" RLS policies.
--
-- Production audit 2026-11-30 (read-only): any signed-in account, including B2B
-- buyers, could INSERT/UPDATE/DELETE finance and stock records because legacy
-- baseline policies were `USING (true)` / `auth.role() = 'authenticated'` while
-- `authenticated` holds table-level ALL privileges (RLS is the only gate).
--
-- Caller audit (Central, Buyer App, Trace, AI Studio, Gifting, Torch Bearer):
--   * Every direct table caller found is an internal Central admin/staff page.
--   * Buyer App reads statements/documents through customerGateway RPCs only.
--   * `invoices` has no direct application caller anywhere.
--   * service_role (Edge Functions, SECURITY DEFINER RPCs) bypasses RLS and is
--     unaffected; SECURITY DEFINER functions touching these tables are unaffected.
--
-- Contract: staff = public.is_internal_staff(auth.uid()) (existing helper, same
-- predicate used by newer Core policies). Display kiosks (TV_*) keep READ only.
-- Forward-only. No data mutation. No table drop. No grant change on tables.
begin;

do $r1_validate$
declare
  v_expected text[][] := array[
    ['invoices', 'Allow authenticated full access on invoices'],
    ['invoices', 'Authenticated read invoices'],
    ['invoices', 'Admins manage invoices'],
    ['store_requisitions', 'Authenticated full access store_requisitions'],
    ['store_requisition_items', 'Authenticated full access store_requisition_items'],
    ['inventory_items', 'Allow authenticated full access on inventory_items'],
    ['inventory_adjustments', 'Allow authenticated full access on inventory_adjustments'],
    ['stock_logs', 'Allow authenticated full access on stock_logs'],
    ['archive_logs', 'Authenticated insert archive_logs'],
    ['daily_production_logs', 'Authenticated can insert daily_production_logs'],
    ['freight_ledger', 'Authenticated can insert freight_ledger'],
    ['inward_material_advice', 'Authenticated can insert inward_material_advice'],
    ['inward_material_advice', 'Authenticated can update inward_material_advice_status'],
    ['inward_material_items', 'Authenticated can insert inward_material_items'],
    ['order_attachments', 'Authenticated can insert order_attachments'],
    ['order_returns', 'Authenticated can insert order_returns'],
    ['daily_production_logs', 'Authenticated can read daily_production_logs'],
    ['freight_ledger', 'Authenticated can read freight_ledger'],
    ['inward_material_items', 'Authenticated can read inward_material_items'],
    ['order_attachments', 'Authenticated can read order_attachments'],
    ['order_returns', 'Authenticated can read order_returns']
  ];
  i int;
begin
  if to_regprocedure('public.is_internal_staff(uuid)') is null then
    raise exception 'R1_P0_IS_INTERNAL_STAFF_MISSING';
  end if;
  if to_regprocedure('public.get_user_role(uuid)') is null then
    raise exception 'R1_P0_GET_USER_ROLE_MISSING';
  end if;
  for i in 1 .. array_length(v_expected, 1) loop
    if not exists (
      select 1 from pg_catalog.pg_policies
      where schemaname = 'public'
        and tablename = v_expected[i][1]
        and policyname = v_expected[i][2]
    ) then
      raise exception 'R1_P0_EXPECTED_POLICY_MISSING_OR_RENAMED: %.%', v_expected[i][1], v_expected[i][2];
    end if;
  end loop;
end;
$r1_validate$;

-- Display kiosks (TV_*) must keep their existing read paths. Read-only helper.
create or replace function public.is_tv_display_role_v1(_user_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.users u
    where u.id = _user_id
      and u.is_active is true
      and upper(coalesce(u.role, '')) in ('TV_DISPLAY', 'TV_ASSEMBLY', 'TV_READY', 'TV_3PGS')
  );
$$;
revoke all on function public.is_tv_display_role_v1(uuid) from public, anon;
grant execute on function public.is_tv_display_role_v1(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- invoices: finance/admin only (no application caller exists), active accounts
-- only. get_user_role() does not check users.is_active, so the active check is
-- explicit; the legacy "Admins manage invoices" policy is recreated with it
-- because permissive policies are OR-ed and would otherwise still admit a
-- deactivated admin.
-- ---------------------------------------------------------------------------
drop policy "Allow authenticated full access on invoices" on public.invoices;
drop policy "Authenticated read invoices" on public.invoices;
drop policy "Admins manage invoices" on public.invoices;
create policy "Finance staff manage invoices" on public.invoices
  for all to authenticated
  using (
    exists (select 1 from public.users u where u.id = auth.uid() and u.is_active is true)
    and public.get_user_role(auth.uid()) = any (array['SUPER_ADMIN', 'ADMIN', 'FINANCE_HEAD', 'FINANCE_EXEC'])
  )
  with check (
    exists (select 1 from public.users u where u.id = auth.uid() and u.is_active is true)
    and public.get_user_role(auth.uid()) = any (array['SUPER_ADMIN', 'ADMIN', 'FINANCE_HEAD', 'FINANCE_EXEC'])
  );
create policy "Admins manage invoices" on public.invoices
  for all to authenticated
  using (
    exists (
      select 1 from public.users u
      where u.id = auth.uid()
        and u.is_active is true
        and u.role = any (array['admin'::text, 'super_admin'::text])
    )
  );

-- ---------------------------------------------------------------------------
-- Stock / requisition tables: operators read, internal staff write.
-- ---------------------------------------------------------------------------
drop policy "Authenticated full access store_requisitions" on public.store_requisitions;
drop policy "Authenticated full access store_requisition_items" on public.store_requisition_items;
drop policy "Allow authenticated full access on inventory_items" on public.inventory_items;
drop policy "Allow authenticated full access on inventory_adjustments" on public.inventory_adjustments;
drop policy "Allow authenticated full access on stock_logs" on public.stock_logs;

do $r1_stock$
declare
  t text;
begin
  foreach t in array array[
    'store_requisitions', 'store_requisition_items', 'inventory_items',
    'inventory_adjustments', 'stock_logs'
  ] loop
    execute format(
      'create policy %I on public.%I for select to authenticated using (public.is_internal_staff(auth.uid()) or public.is_tv_display_role_v1(auth.uid()))',
      t || '_operator_read', t);
    execute format(
      'create policy %I on public.%I for insert to authenticated with check (public.is_internal_staff(auth.uid()))',
      t || '_staff_insert', t);
    execute format(
      'create policy %I on public.%I for update to authenticated using (public.is_internal_staff(auth.uid())) with check (public.is_internal_staff(auth.uid()))',
      t || '_staff_update', t);
    execute format(
      'create policy %I on public.%I for delete to authenticated using (public.is_internal_staff(auth.uid()))',
      t || '_staff_delete', t);
  end loop;
end;
$r1_stock$;

-- ---------------------------------------------------------------------------
-- Insert-only ERP ledgers: internal staff only.
-- ---------------------------------------------------------------------------
drop policy "Authenticated insert archive_logs" on public.archive_logs;
create policy archive_logs_staff_insert on public.archive_logs
  for insert to authenticated with check (public.is_internal_staff(auth.uid()));

drop policy "Authenticated can insert daily_production_logs" on public.daily_production_logs;
create policy daily_production_logs_staff_insert on public.daily_production_logs
  for insert to authenticated with check (public.is_internal_staff(auth.uid()));

drop policy "Authenticated can insert freight_ledger" on public.freight_ledger;
create policy freight_ledger_staff_insert on public.freight_ledger
  for insert to authenticated with check (public.is_internal_staff(auth.uid()));

drop policy "Authenticated can insert inward_material_advice" on public.inward_material_advice;
create policy inward_material_advice_staff_insert on public.inward_material_advice
  for insert to authenticated with check (public.is_internal_staff(auth.uid()));

drop policy "Authenticated can update inward_material_advice_status" on public.inward_material_advice;
create policy inward_material_advice_staff_update on public.inward_material_advice
  for update to authenticated
  using (public.is_internal_staff(auth.uid()))
  with check (public.is_internal_staff(auth.uid()));

drop policy "Authenticated can insert inward_material_items" on public.inward_material_items;
create policy inward_material_items_staff_insert on public.inward_material_items
  for insert to authenticated with check (public.is_internal_staff(auth.uid()));

drop policy "Authenticated can insert order_attachments" on public.order_attachments;
create policy order_attachments_staff_insert on public.order_attachments
  for insert to authenticated with check (public.is_internal_staff(auth.uid()));

drop policy "Authenticated can insert order_returns" on public.order_returns;
create policy order_returns_staff_insert on public.order_returns
  for insert to authenticated with check (public.is_internal_staff(auth.uid()));

-- ---------------------------------------------------------------------------
-- Read paths of ledgers whose only callers are internal staff pages.
-- Buyer App has no direct access; TV kiosks keep read where views need it.
-- ---------------------------------------------------------------------------
drop policy "Authenticated can read daily_production_logs" on public.daily_production_logs;
create policy daily_production_logs_operator_read on public.daily_production_logs
  for select to authenticated
  using (public.is_internal_staff(auth.uid()) or public.is_tv_display_role_v1(auth.uid()));

drop policy "Authenticated can read freight_ledger" on public.freight_ledger;
create policy freight_ledger_staff_read on public.freight_ledger
  for select to authenticated using (public.is_internal_staff(auth.uid()));

drop policy "Authenticated can read inward_material_items" on public.inward_material_items;
create policy inward_material_items_staff_read on public.inward_material_items
  for select to authenticated using (public.is_internal_staff(auth.uid()));

drop policy "Authenticated can read order_attachments" on public.order_attachments;
create policy order_attachments_staff_read on public.order_attachments
  for select to authenticated using (public.is_internal_staff(auth.uid()));

drop policy "Authenticated can read order_returns" on public.order_returns;
create policy order_returns_staff_read on public.order_returns
  for select to authenticated using (public.is_internal_staff(auth.uid()));

-- Trigger function must never be a public RPC surface. Triggers are unaffected:
-- EXECUTE on a trigger function is checked at CREATE TRIGGER time only.
revoke execute on function public.recalculate_erp_order_financials() from public, anon;

commit;
