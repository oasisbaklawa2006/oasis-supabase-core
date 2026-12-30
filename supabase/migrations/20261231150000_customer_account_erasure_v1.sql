-- Carry out a buyer's account deletion request. Until now 'completed' only recorded that someone had done it by hand,
-- and nothing did it. This removes the login and the person's contact details and keeps the company, orders, invoices,
-- payments and support history, which is what the Buyer app tells the customer. It cannot be undone, runs only when an
-- administrator calls it for an open request, and deleting nothing happens on release.

create function public.erase_customer_account_v1(p_request_id uuid, p_note text default null)
returns table (request_id uuid, status text, decided_at timestamptz)
language plpgsql security definer set search_path = pg_catalog, public, auth
as $$
#variable_conflict use_column
declare
  v_actor uuid := auth.uid();
  v_request public.customer_account_deletion_requests%rowtype;
  v_user uuid;
  v_note text := coalesce(nullif(btrim(coalesce(p_note, '')), ''), 'Login and personal contact details removed');
  v_gone constant text := 'Deleted account';
begin
  if v_actor is null or not public.is_admin() then
    raise exception 'ACCOUNT_DELETION_ADMIN_REQUIRED' using errcode = '42501';
  end if;
  if length(v_note) > 1000 then
    raise exception 'ACCOUNT_DELETION_NOTE_REQUIRED' using errcode = '22023';
  end if;
  select * into v_request from public.customer_account_deletion_requests r where r.id = p_request_id for update;
  if not found then
    raise exception 'ACCOUNT_DELETION_REQUEST_NOT_FOUND' using errcode = 'P0002';
  end if;
  if v_request.status not in ('requested', 'in_review') or v_request.user_id is null then
    raise exception 'ACCOUNT_DELETION_REQUEST_CLOSED' using errcode = '55000';
  end if;
  v_user := v_request.user_id;
  -- Staff accounts are removed through staff deactivation, never through this.
  if v_user = v_actor or public.is_internal_staff(v_user) then
    raise exception 'ACCOUNT_DELETION_CUSTOMER_ONLY' using errcode = '42501';
  end if;

  update public.profiles set full_name = v_gone, email = null, mobile_number = null, is_approved = false,
    status = 'deleted' where id = v_user;
  update public.users set name = v_gone, full_name = v_gone, email = null, phone = null, mobile_number = null,
    secondary_phones = null, is_active = false, deleted_at = coalesce(deleted_at, statement_timestamp())
    where id = v_user;
  -- The business record of the application stays; the person's contact details go.
  update public.b2b_applications set contact_name = null, contact_person = null, contact_email = null,
    contact_phone = null, mobile_number = null where user_id = v_user;
  update public.identity_profiles set display_name = null, phone = null, updated_at = statement_timestamp()
    where user_id = v_user;
  update public.ols_profiles_light set full_name = null, email = null, updated_at = statement_timestamp()
    where user_id = v_user;
  delete from public.customer_product_favourites where user_id = v_user;
  delete from public.notifications where user_id = v_user;

  -- No further sign-in or token refresh. The login row stays because orders and audit records point at it.
  update auth.users set email = null, phone = null, encrypted_password = null, raw_user_meta_data = '{}'::jsonb,
    banned_until = statement_timestamp() + interval '100 years' where id = v_user;
  delete from auth.identities where user_id = v_user;
  delete from auth.sessions where user_id = v_user;
  delete from auth.refresh_tokens where user_id = v_user::text;

  insert into public.audit_logs (actor_id, module_name, entity_name, entity_id, action_type, reason, risk_level)
  values (v_actor, 'UserAdmin', 'customer_account_deletion_requests', p_request_id::text, 'CUSTOMER_ACCOUNT_ERASED',
    v_note, 'HIGH');

  return query
  update public.customer_account_deletion_requests r
  set status = 'completed', reason = null, decided_at = statement_timestamp(), decided_by = v_actor,
      decision_note = v_note, updated_at = statement_timestamp()
  where r.id = p_request_id
  returning r.id, r.status, r.decided_at;
end;
$$;

revoke all on function public.erase_customer_account_v1(uuid, text) from public, anon, authenticated, service_role;
grant execute on function public.erase_customer_account_v1(uuid, text) to authenticated;

notify pgrst, 'reload schema';
