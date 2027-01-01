-- Release audit G1-10: any active staff login, including the production floor,
-- could read every other person's profile, every company and every price.
--
-- Proposed matrix (D1), for owner review before merge:
--   profiles  - drop the blanket staff read. Own row stays readable, and the
--               manager roles named in "Users read own profile only" keep theirs.
--   companies - production floor, production department heads and the third-party
--               store no longer read the customer list.
--   pricing   - commercial and management roles only.
drop policy if exists "Staff read profiles" on public.profiles;

drop policy if exists "Staff read all companies" on public.companies;
create policy "Staff read all companies"
  on public.companies for select to authenticated
  using (
    public.is_internal_staff(auth.uid())
    and upper(coalesce(public.get_user_role(auth.uid()), '')) not in (
      'SALES_EXECUTIVE', 'STORE_3RD_PARTY',
      'PROD_ARABIC', 'PROD_ARABIC_SWEETS', 'PROD_BAKERY', 'PROD_CHOCOLATE',
      'PROD_DATES', 'PROD_DRAGEES', 'PROD_FUSION', 'PROD_NUTS',
      'HOD_ARABIC', 'HOD_BAKERY', 'HOD_CHOCOLATE', 'HOD_DATES',
      'HOD_DRAGEES', 'HOD_FUSION', 'HOD_NUTS'
    )
  );

drop policy if exists "Internal staff read product_pricing_rules" on public.product_pricing_rules;
create policy "Internal staff read product_pricing_rules"
  on public.product_pricing_rules for select to authenticated
  using (
    public.is_internal_staff(auth.uid())
    and upper(coalesce(public.get_user_role(auth.uid()), '')) in (
      'SUPER_ADMIN', 'ADMIN', 'OPERATIONS_MANAGER', 'FINANCE_HEAD',
      'FINANCE_EXEC', 'SALES_EXECUTIVE', 'SUPPORT_EXECUTIVE'
    )
  );
