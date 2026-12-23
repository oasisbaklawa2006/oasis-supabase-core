begin;

-- The latest order-update permission for one contact at one company. The phone
-- must still be the one that was confirmed. On a tie, no permission wins.
create function public.whatsapp_order_notice_preference_v1(p_contact_id uuid, p_company_id uuid)
returns setof public.whatsapp_communication_preferences
language sql
stable
security definer
set search_path = pg_catalog, public, pg_temp
as $$
  select p.*
  from public.whatsapp_contacts contact
  join public.whatsapp_case_identities i
    on i.party_type = 'CONTACT' and i.party_id = contact.id
    and i.identity_role = 'SUBMITTING_SENDER' and i.resolution_status = 'CONFIRMED'
    and public.whatsapp_phone_digits_v1(i.phone_e164) = public.whatsapp_phone_digits_v1(contact.phone_number)
  join public.whatsapp_communication_cases c on c.id = i.case_id and c.company_id = p_company_id
  join public.whatsapp_communication_preferences p on p.identity_id = i.id
  where contact.id = p_contact_id
    and p.communication_class = 'TRANSACTIONAL'
    and p.effective_from <= statement_timestamp()
  order by p.effective_from desc, (p.consent_status = 'OPTED_IN'), p.created_at desc
  limit 1
$$;

-- Until when this contact may be told about this company's sales orders.
create function public.whatsapp_order_notice_authorized_until_v1(p_contact_id uuid, p_company_id uuid)
returns timestamptz
language sql
stable
security definer
set search_path = pg_catalog, public, pg_temp
as $$
  select max(a.valid_until)
  from public.whatsapp_sender_commercial_authorizations a
  where a.contact_id = p_contact_id and a.company_id = p_company_id
    and a.status = 'ACTIVE' and a.revoked_at is null
    and a.valid_until > statement_timestamp()
    and a.disclosure_scope @> array['sales_order']::text[]
$$;

-- The only recipient authority for automatic WhatsApp order notices. The caller
-- names an order and a notice; Core decides whether the event really happened,
-- who may receive it and what it says. companies.phone is never used.
create function public.whatsapp_order_notice_target_v1(p_order_id uuid, p_notice text)
returns jsonb
language plpgsql
stable
security definer
set search_path = pg_catalog, public, pg_temp
as $$
declare
  v_order record;
  v_phones text[];
begin
  if p_notice is null or p_notice not in ('order_confirmed', 'order_dispatched', 'order_delivered') then
    raise exception 'WA_ORDER_NOTICE_INVALID' using errcode = '22023';
  end if;

  select o.id, o.company_id, o.order_number, lower(o.status) as status,
    c.business_name, c.status as company_status, c.is_frozen
  into v_order
  from public.orders o
  join public.companies c on c.id = o.company_id
  where o.id = p_order_id;
  if not found then
    return jsonb_build_object('reason', 'WA_NOTICE_ORDER_NOT_FOUND');
  end if;
  if v_order.company_status is distinct from 'active' or v_order.is_frozen is distinct from false then
    return jsonb_build_object('reason', 'WA_NOTICE_COMPANY_NOT_ACTIVE');
  end if;

  -- Dispatch and delivery need their immutable proof, not only a status.
  if not (case p_notice
    when 'order_confirmed' then v_order.status in ('manufacturing', 'in_production')
    when 'order_dispatched' then v_order.status = 'dispatched'
      and exists (select 1 from public.dispatch_proof_packets d where d.order_id = v_order.id)
      and not exists (select 1 from public.delivery_proofs d where d.order_id = v_order.id)
    else exists (select 1 from public.delivery_proofs d where d.order_id = v_order.id)
  end) then
    return jsonb_build_object('reason', 'WA_NOTICE_EVENT_NOT_PROVEN');
  end if;

  -- One phone, authorized for this company's sales orders, with permission.
  select array_agg(distinct public.whatsapp_phone_digits_v1(contact.phone_number)) into v_phones
  from (
    select distinct a.contact_id
    from public.whatsapp_sender_commercial_authorizations a
    where a.company_id = v_order.company_id
  ) candidate
  join public.whatsapp_contacts contact on contact.id = candidate.contact_id
  cross join lateral public.whatsapp_order_notice_preference_v1(contact.id, v_order.company_id) latest
  where public.whatsapp_order_notice_authorized_until_v1(contact.id, v_order.company_id) is not null
    and latest.consent_status = 'OPTED_IN'
    and (latest.effective_until is null or latest.effective_until > statement_timestamp())
    -- Nothing applies quiet hours or daily limits yet, so they refuse.
    and latest.quiet_hours_start is null
    and latest.max_messages_per_day is null;

  if v_phones is null then
    return jsonb_build_object('reason', 'WA_NOTICE_PERMISSION_MISSING');
  end if;
  if cardinality(v_phones) > 1 then
    return jsonb_build_object('reason', 'WA_NOTICE_RECIPIENT_AMBIGUOUS');
  end if;
  return jsonb_build_object(
    'phone', v_phones[1],
    'customer', v_order.business_name,
    'order_number', v_order.order_number
  );
end;
$$;

create function public.get_whatsapp_order_notice_permission_v1(p_case_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare
  v_result jsonb;
begin
  if not public.has_whatsapp_permission('wa.intake.read') then
    raise exception 'WA_INTAKE_READ_REQUIRED' using errcode = '42501';
  end if;
  select jsonb_build_object(
    'case_id', c.id,
    'status', latest.consent_status,
    'recorded_at', latest.effective_from,
    'reason', latest.reason,
    'authorized_until', public.whatsapp_order_notice_authorized_until_v1(k.contact_id, c.company_id)
  ) into v_result
  from public.whatsapp_communication_cases c
  join public.whatsapp_message_packets k on k.id = c.packet_id
  left join lateral public.whatsapp_order_notice_preference_v1(k.contact_id, c.company_id) latest on true
  where c.id = p_case_id;
  if v_result is null then
    raise exception 'WA_CASE_NOT_FOUND' using errcode = 'P0002';
  end if;
  return v_result;
end;
$$;

-- Staff record what the customer agreed to and how. Rows are append-only.
create function public.record_whatsapp_order_notice_permission_v1(
  p_case_id uuid, p_status text, p_method text, p_note text
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare
  v_contact_id uuid;
  v_company_id uuid;
  v_identity_id uuid;
  v_note text := btrim(coalesce(p_note, ''));
begin
  if p_status is null or p_status not in ('OPTED_IN', 'OPTED_OUT') then
    raise exception 'WA_CONSENT_STATUS_INVALID' using errcode = '22023';
  end if;
  if not public.has_whatsapp_permission(
    case p_status when 'OPTED_OUT' then 'wa.reply.send' else 'wa.disclosure.authorize' end
  ) then
    raise exception 'WA_CONSENT_AUTHORITY_REQUIRED' using errcode = '42501';
  end if;
  if p_method is null or p_method not in ('WHATSAPP', 'PHONE_CALL', 'EMAIL', 'IN_PERSON') then
    raise exception 'WA_CONSENT_METHOD_REQUIRED' using errcode = '22023';
  end if;
  if length(v_note) not between 5 and 500 then
    raise exception 'WA_CONSENT_REASON_REQUIRED' using errcode = '22023';
  end if;

  select k.contact_id, c.company_id, i.id into v_contact_id, v_company_id, v_identity_id
  from public.whatsapp_communication_cases c
  join public.whatsapp_message_packets k on k.id = c.packet_id
  join public.whatsapp_contacts contact on contact.id = k.contact_id
  join public.whatsapp_case_identities i on i.case_id = c.id
    and i.identity_role = 'SUBMITTING_SENDER' and i.resolution_status = 'CONFIRMED'
    and i.party_type = 'CONTACT' and i.party_id = k.contact_id
    and public.whatsapp_phone_digits_v1(i.phone_e164) = public.whatsapp_phone_digits_v1(contact.phone_number)
  where c.id = p_case_id and c.company_id is not null
  for update of c;
  if not found then
    raise exception 'WA_NOTICE_CUSTOMER_NOT_CONFIRMED' using errcode = 'P0001';
  end if;
  if p_status = 'OPTED_IN' then
    if public.whatsapp_order_notice_authorized_until_v1(v_contact_id, v_company_id) is null then
      raise exception 'WA_NOTICE_SALES_ORDER_AUTHORITY_REQUIRED' using errcode = 'P0001';
    end if;
    if (select opted_out from public.whatsapp_contact_policy_v1(v_contact_id)) is distinct from false then
      raise exception 'WA_CONTACT_OPTED_OUT' using errcode = 'P0001';
    end if;
  end if;

  insert into public.whatsapp_communication_preferences(
    identity_id, communication_class, consent_status, effective_from, recorded_by, reason, correlation_key
  ) values (
    v_identity_id, 'TRANSACTIONAL', p_status, statement_timestamp(), auth.uid(),
    p_method || ': ' || v_note, 'order-notice:' || gen_random_uuid()
  );
  return public.get_whatsapp_order_notice_permission_v1(p_case_id);
end;
$$;

revoke all on function
  public.whatsapp_order_notice_preference_v1(uuid, uuid),
  public.whatsapp_order_notice_authorized_until_v1(uuid, uuid),
  public.whatsapp_order_notice_target_v1(uuid, text),
  public.get_whatsapp_order_notice_permission_v1(uuid),
  public.record_whatsapp_order_notice_permission_v1(uuid, text, text, text)
from public, anon, authenticated, service_role;
grant execute on function public.get_whatsapp_order_notice_permission_v1(uuid) to authenticated;
grant execute on function public.record_whatsapp_order_notice_permission_v1(uuid, text, text, text) to authenticated;
grant execute on function public.whatsapp_order_notice_target_v1(uuid, text) to service_role;

comment on function public.whatsapp_order_notice_target_v1(uuid, text) is
  'Recipient and wording facts for an automatic WhatsApp order notice, or the reason it may not be sent.';

commit;
