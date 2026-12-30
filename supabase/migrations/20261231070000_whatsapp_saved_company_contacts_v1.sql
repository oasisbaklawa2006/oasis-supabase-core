-- Save a WhatsApp sender's number against a customer, like adding a contact on a phone.
--
-- Confirming the customer on a case applied to that case only, unless prices or balances were also opened to the
-- sender. So the same person was asked about again. A saved contact is one more place the company's numbers are read
-- from, next to the company phone and delivery contacts. It says who is writing. It opens no prices, balances or
-- other details: that still needs a commercial disclosure authorization. Staff numbers cannot be saved.
--
-- One number on two customers still stops at AMBIGUOUS. Inactive customers still never match.

begin;

create table public.whatsapp_company_contacts (
  id uuid primary key default gen_random_uuid(),
  phone_normalized text not null check (length(phone_normalized) >= 10),
  company_id uuid not null references public.companies(id),
  contact_name text not null check (length(btrim(contact_name)) between 1 and 200),
  created_by uuid not null references public.users(id),
  created_at timestamptz not null default now(),
  removed_by uuid references public.users(id),
  removed_at timestamptz
);

create unique index whatsapp_company_contacts_live_uq
  on public.whatsapp_company_contacts (phone_normalized, company_id) where removed_at is null;

alter table public.whatsapp_company_contacts enable row level security;
revoke all on table public.whatsapp_company_contacts from public, anon, authenticated;

create function public.save_whatsapp_company_contact_v1(p_contact_id uuid, p_company_id uuid, p_contact_name text)
returns uuid
language plpgsql
security definer
set search_path = pg_catalog, public, auth
as $$
declare
  v_actor uuid := auth.uid();
  v_name text := btrim(coalesce(p_contact_name, ''));
  v_phone text;
  v_id uuid;
begin
  if v_actor is null or not public.has_whatsapp_permission('wa.intake.triage') then
    raise exception 'WhatsApp triage permission required' using errcode = '42501';
  end if;
  if length(v_name) not between 1 and 200 then
    raise exception 'contact name required' using errcode = '22023';
  end if;

  select public.whatsapp_normalize_identity_phone(phone_number) into v_phone
  from public.whatsapp_contacts where id = p_contact_id;
  if not found or length(coalesce(v_phone, '')) < 10 then
    raise exception 'WhatsApp contact with a phone number required' using errcode = '22023';
  end if;
  if public.whatsapp_contact_is_verified_staff(p_contact_id) then
    raise exception 'staff numbers cannot be saved as customer contacts' using errcode = '22023';
  end if;
  if not exists (
    select 1 from public.companies c
    where c.id = p_company_id and lower(coalesce(c.status, '')) in ('active', 'approved')
  ) then
    raise exception 'active customer required' using errcode = '22023';
  end if;

  insert into public.whatsapp_company_contacts (phone_normalized, company_id, contact_name, created_by)
  values (v_phone, p_company_id, v_name, v_actor)
  on conflict (phone_normalized, company_id) where removed_at is null
    do update set contact_name = excluded.contact_name
  returning id into v_id;

  update public.whatsapp_contacts set customer_name = v_name, updated_at = now() where id = p_contact_id;

  return v_id;
end;
$$;

revoke all on function public.save_whatsapp_company_contact_v1(uuid, uuid, text) from public, anon;
grant execute on function public.save_whatsapp_company_contact_v1(uuid, uuid, text) to authenticated;

create function public.remove_whatsapp_company_contact_v1(p_id uuid)
returns void
language plpgsql
security definer
set search_path = pg_catalog, public, auth
as $$
begin
  if auth.uid() is null or not public.has_whatsapp_permission('wa.intake.triage') then
    raise exception 'WhatsApp triage permission required' using errcode = '42501';
  end if;
  update public.whatsapp_company_contacts
  set removed_by = auth.uid(), removed_at = now()
  where id = p_id and removed_at is null;
  if not found then
    raise exception 'saved contact not found' using errcode = 'P0002';
  end if;
end;
$$;

revoke all on function public.remove_whatsapp_company_contact_v1(uuid) from public, anon;
grant execute on function public.remove_whatsapp_company_contact_v1(uuid) to authenticated;

create or replace function public.whatsapp_match_companies_by_normalized_phone(p_phone text)
returns uuid[]
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  with active_companies as (
    select c.id
    from public.companies c
    where lower(coalesce(c.status, '')) in ('active', 'approved')
  )
  select coalesce(array_agg(distinct x.company_id), '{}'::uuid[])
  from (
    select c.id as company_id
    from public.companies c
    join active_companies ac on ac.id = c.id
    where public.whatsapp_normalize_identity_phone(c.phone) = p_phone
    union
    select da.company_id
    from public.delivery_addresses da
    join active_companies ac on ac.id = da.company_id
    where public.whatsapp_normalize_identity_phone(da.contact_phone) = p_phone
    union
    select c.id
    from public.b2b_applications ba
    join public.companies c on upper(regexp_replace(coalesce(c.gst_number, ''), '\s', '', 'g'))
      = upper(regexp_replace(coalesce(ba.gst_number, ''), '\s', '', 'g'))
    join active_companies ac on ac.id = c.id
    where ba.status = 'approved'
      and coalesce(c.gst_number, '') <> ''
      and (
        public.whatsapp_normalize_identity_phone(ba.contact_phone) = p_phone
        or public.whatsapp_normalize_identity_phone(ba.mobile_number) = p_phone
      )
    union
    select cc.company_id
    from public.whatsapp_company_contacts cc
    join active_companies ac on ac.id = cc.company_id
    where cc.removed_at is null and cc.phone_normalized = p_phone
  ) x;
$$;

revoke all on function public.whatsapp_match_companies_by_normalized_phone(text) from public, anon, authenticated;
grant execute on function public.whatsapp_match_companies_by_normalized_phone(text) to service_role;

commit;
