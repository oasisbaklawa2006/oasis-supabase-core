-- Release audit G1-10: most staff could read every profile, company and price
-- rule. Scope follows the owner-approved table of 1 January 2027. Everyone
-- keeps their own profile and buyers keep their own company.

create or replace function public.staff_read_scope_v1(p_kind text)
returns boolean
language sql
stable
set search_path = pg_catalog, public
as $$
  select case upper(coalesce(public.get_user_role(auth.uid()),''))
    when 'SUPER_ADMIN' then true
    when 'ADMIN' then true
    when 'OWNER' then true
    when 'FINANCE_HEAD' then true
    when 'FINANCE_EXEC' then true
    when 'FINANCE_AUDITOR' then true
    when 'OPERATIONS_MANAGER' then true
    when 'SUPPORT_EXECUTIVE' then p_kind in ('profiles','companies')
    when 'SALES_EXECUTIVE' then p_kind = 'pricing'
    when 'DISPATCH_HEAD' then p_kind = 'companies'
    when 'DISPATCH_MANAGER' then p_kind = 'companies'
    when 'DISPATCH_INCHARGE' then p_kind = 'companies'
    when 'STORE_INCHARGE' then p_kind = 'companies'
    when 'STORE_READY_GOODS' then p_kind = 'companies'
    when 'STORE_3RD_PARTY' then p_kind = 'companies'
    when 'RGS_ADMIN' then p_kind = 'companies'
    else false
  end
$$;

revoke all on function public.staff_read_scope_v1(text) from public, anon;
grant execute on function public.staff_read_scope_v1(text) to authenticated, service_role;

-- Profiles. Sales executives see only their assigned clients.
drop policy if exists "Users read own profile only" on public.profiles;
drop policy if exists "Staff read profiles" on public.profiles;
create policy "Staff read profiles"
  on public.profiles for select to authenticated
  using (
    public.staff_read_scope_v1('profiles')
    or (
      upper(coalesce(public.get_user_role(auth.uid()),'')) = 'SALES_EXECUTIVE'
      and company_id is not null
      and public.is_account_manager(auth.uid(), company_id)
    )
  );

-- A staff member may not update a profile they may not read.
drop policy if exists "Staff manage profiles" on public.profiles;
create policy "Staff manage profiles"
  on public.profiles for update to authenticated
  using (
    public.is_internal_staff(auth.uid())
    and (
      public.staff_read_scope_v1('profiles')
      or (company_id is not null and public.is_account_manager(auth.uid(), company_id))
    )
  )
  with check (public.is_internal_staff(auth.uid()));

-- Companies. "Sales executives read assigned companies" and
-- "Buyers read own companies" are unchanged.
drop policy if exists "Staff read all companies" on public.companies;
create policy "Staff read all companies"
  on public.companies for select to authenticated
  using (public.staff_read_scope_v1('companies'));

drop policy if exists "Buyers see own company, admins see all" on public.companies;
create policy "Buyers see own company, admins see all"
  on public.companies for select to authenticated
  using (
    id = (select users.company_id from public.users where users.id = auth.uid() limit 1)
    or id = (select profiles.company_id from public.profiles where profiles.id = auth.uid() limit 1)
  );

-- Price rules. "Admins manage product_pricing_rules" is unchanged.
drop policy if exists "Internal staff read product_pricing_rules" on public.product_pricing_rules;
create policy "Internal staff read product_pricing_rules"
  on public.product_pricing_rules for select to authenticated
  using (
    -- finance_auditor is in the approved table but is not an internal staff role.
    (public.is_internal_staff(auth.uid())
     or upper(coalesce(public.get_user_role(auth.uid()),'')) = 'FINANCE_AUDITOR')
    and public.staff_read_scope_v1('pricing')
  );
