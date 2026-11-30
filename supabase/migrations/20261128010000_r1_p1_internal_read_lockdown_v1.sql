-- R1 / P1 — internal-table SELECT lockdown for legacy "any authenticated user" reads.
--
-- Production audit 2026-11-30 (read-only): any signed-in account, including B2B
-- buyers, could SELECT payroll/commission, notification outbox (recipient phone,
-- email and message bodies), RBAC maps, system settings and pricing slabs.
--
-- Caller audit (Central, Buyer App, Trace, AI Studio, Gifting, Torch Bearer):
--   * Every direct caller of these tables is an internal Central admin page,
--     except the in-app notification inbox, which legitimately serves buyers
--     their own rows (user_id = caller, or company broadcast rows).
--   * `exchange_rates` is read by Central's app-wide CurrencyProvider for every
--     signed-in role and holds non-sensitive FX data. It is intentionally NOT
--     changed here (verified legitimate buyer read path).
--   * service_role / SECURITY DEFINER paths bypass RLS and are unaffected.
-- Forward-only. No data mutation. Write policies are not touched.
begin;

do $r1b_validate$
declare
  v_expected text[][] := array[
    ['commission_payouts', 'Authenticated read commission_payouts'],
    ['notification_outbox', 'Enable read access for authenticated users'],
    ['notifications', 'Authenticated read notifications'],
    ['permissions', 'Authenticated can read permissions'],
    ['roles', 'Authenticated can read roles'],
    ['role_permission_map', 'Authenticated can read role_permission_map'],
    ['system_settings', 'Authenticated can read system_settings'],
    ['pricing_slabs', 'Authenticated can read pricing_slabs']
  ];
  i int;
begin
  if to_regprocedure('public.is_internal_staff(uuid)') is null then
    raise exception 'R1B_IS_INTERNAL_STAFF_MISSING';
  end if;
  if to_regprocedure('public.get_user_role(uuid)') is null then
    raise exception 'R1B_GET_USER_ROLE_MISSING';
  end if;
  if to_regprocedure('public.auth_buyer_company_id()') is null then
    raise exception 'R1B_AUTH_BUYER_COMPANY_ID_MISSING';
  end if;
  for i in 1 .. array_length(v_expected, 1) loop
    if not exists (
      select 1 from pg_catalog.pg_policies
      where schemaname = 'public'
        and tablename = v_expected[i][1]
        and policyname = v_expected[i][2]
        and cmd = 'SELECT'
    ) then
      raise exception 'R1B_EXPECTED_POLICY_MISSING_OR_RENAMED: %.%', v_expected[i][1], v_expected[i][2];
    end if;
  end loop;
end;
$r1b_validate$;

-- Identical to the helper in the R1 P0 migration; create-or-replace keeps the
-- two migrations order-independent.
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

-- Payroll-sensitive: finance/admin only (only the Central finance admin screen reads it).
-- Active accounts only: get_user_role() does not check users.is_active.
drop policy "Authenticated read commission_payouts" on public.commission_payouts;
create policy commission_payouts_finance_read on public.commission_payouts
  for select to authenticated
  using (
    exists (select 1 from public.users u where u.id = auth.uid() and u.is_active is true)
    and public.get_user_role(auth.uid()) = any (array['SUPER_ADMIN', 'ADMIN', 'FINANCE_HEAD', 'FINANCE_EXEC'])
  );

-- Outbox holds recipient phone/email and message bodies: staff and kiosks only.
drop policy "Enable read access for authenticated users" on public.notification_outbox;
create policy notification_outbox_operator_read on public.notification_outbox
  for select to authenticated
  using (public.is_internal_staff(auth.uid()) or public.is_tv_display_role_v1(auth.uid()));

-- In-app inbox: own rows, or company broadcast rows for the caller's buyer
-- company, or internal staff. Mirrors Central's inboxScopeMatchesRow().
drop policy "Authenticated read notifications" on public.notifications;
create policy notifications_scoped_read on public.notifications
  for select to authenticated
  using (
    public.is_internal_staff(auth.uid())
    or user_id = auth.uid()
    or (user_id is null and company_id is not null and company_id = public.auth_buyer_company_id())
  );

-- RBAC catalogue, system settings, commercial slabs: staff and kiosks only.
drop policy "Authenticated can read permissions" on public.permissions;
create policy permissions_operator_read on public.permissions
  for select to authenticated
  using (public.is_internal_staff(auth.uid()) or public.is_tv_display_role_v1(auth.uid()));

drop policy "Authenticated can read roles" on public.roles;
create policy roles_operator_read on public.roles
  for select to authenticated
  using (public.is_internal_staff(auth.uid()) or public.is_tv_display_role_v1(auth.uid()));

drop policy "Authenticated can read role_permission_map" on public.role_permission_map;
create policy role_permission_map_operator_read on public.role_permission_map
  for select to authenticated
  using (public.is_internal_staff(auth.uid()) or public.is_tv_display_role_v1(auth.uid()));

drop policy "Authenticated can read system_settings" on public.system_settings;
create policy system_settings_operator_read on public.system_settings
  for select to authenticated
  using (public.is_internal_staff(auth.uid()) or public.is_tv_display_role_v1(auth.uid()));

drop policy "Authenticated can read pricing_slabs" on public.pricing_slabs;
create policy pricing_slabs_staff_read on public.pricing_slabs
  for select to authenticated
  using (public.is_internal_staff(auth.uid()));

commit;
