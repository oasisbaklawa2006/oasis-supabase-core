-- Release audit wave 2: G1-01, G1-13.

-- G1-01: no staff provisioning path created public.profiles, and Central
-- refuses sign-in without one. A trigger covers every path.
create or replace function public.ensure_staff_profile_v1()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
begin
  if new.is_active and new.deleted_at is null
     and exists (select 1 from public.staff_provisionable_roles r where r.role_key = lower(new.role))
     and exists (select 1 from auth.users a where a.id = new.id) then
    insert into public.profiles (id, email, full_name, role, department)
    values (new.id, new.email, new.full_name, upper(new.role), new.department)
    on conflict (id) do nothing;
  end if;
  return null;
end $$;

revoke all on function public.ensure_staff_profile_v1() from public, anon, authenticated;

drop trigger if exists trg_ensure_staff_profile on public.users;
create trigger trg_ensure_staff_profile
  after insert or update of role, is_active, deleted_at on public.users
  for each row execute function public.ensure_staff_profile_v1();

-- Backfill staff who already lack one.
insert into public.profiles (id, email, full_name, role, department)
select u.id, u.email, u.full_name, upper(u.role), u.department
  from public.users u
  join auth.users a on a.id = u.id
 where u.is_active and u.deleted_at is null
   and exists (select 1 from public.staff_provisionable_roles r where r.role_key = lower(u.role))
on conflict (id) do nothing;

-- G1-13: any staff login, including gate and production floor, could create
-- companies.
drop policy if exists companies_staff_insert on public.companies;
create policy companies_staff_insert
  on public.companies for insert to authenticated
  with check (
    public.is_internal_staff(auth.uid())
    and upper(coalesce(public.get_user_role(auth.uid()),'')) <> 'SALES_EXECUTIVE'
    and upper(coalesce(public.get_user_role(auth.uid()),'')) in
      ('SUPER_ADMIN','ADMIN','OWNER','OPERATIONS_MANAGER','SUPPORT_EXECUTIVE',
       'FINANCE_HEAD','FINANCE_EXEC')
  );
