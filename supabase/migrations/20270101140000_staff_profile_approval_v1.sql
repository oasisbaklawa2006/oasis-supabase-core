-- Release audit wave 3: G1-01 (continued).
--
-- enforce_profile_approval_for_staff() auto-approves only the roles listed in
-- is_staff_role(). A profile created by ensure_staff_profile_v1() for a
-- provisioned owner, finance_auditor or TV account therefore stayed 'pending',
-- and Central refused the sign-in with "Account pending approval".
--
-- catalogue_contributor is left pending on purpose: it is not a Central staff
-- role and signs in to AI Studio through its own membership.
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
    insert into public.profiles (id, email, full_name, role, department, is_approved, status)
    values (new.id, new.email, new.full_name, upper(new.role), new.department,
            lower(new.role) <> 'catalogue_contributor',
            case when lower(new.role) = 'catalogue_contributor' then 'pending' else 'approved' end)
    on conflict (id) do nothing;
  end if;
  return null;
end $$;

revoke all on function public.ensure_staff_profile_v1() from public, anon, authenticated;

-- Approve the profiles already left pending. Only rows still 'pending' whose
-- profile role matches the account role; blocked or rejected rows are untouched.
update public.profiles p
   set status = 'approved', is_approved = true
  from public.users u
 where u.id = p.id
   and u.is_active and u.deleted_at is null
   and lower(u.role) in ('owner', 'finance_auditor', 'tv_assembly', 'tv_display', 'tv_ready')
   and upper(p.role) = upper(u.role)
   and p.status = 'pending';
