begin;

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

  -- One contact, authorized for this company's sales orders, whose confirmed
  -- company identity has recorded permission for transactional messages.
  select array_agg(distinct recipient.phone) into v_phones
  from (
    select public.whatsapp_phone_digits_v1(contact.phone_number) as phone
    from public.whatsapp_sender_commercial_authorizations a
    join public.whatsapp_contacts contact on contact.id = a.contact_id
    where a.company_id = v_order.company_id
      and a.status = 'ACTIVE'
      and a.revoked_at is null
      and a.valid_until > now()
      and a.disclosure_scope @> array['sales_order']::text[]
  ) recipient
  cross join lateral (
    -- The latest record wins, and on a tie anything but permission wins.
    select p.consent_status, p.effective_until, p.quiet_hours_start, p.max_messages_per_day
    from public.whatsapp_case_identities i
    join public.whatsapp_communication_preferences p on p.identity_id = i.id
    where i.party_type = 'COMPANY'
      and i.party_id = v_order.company_id
      and i.resolution_status = 'CONFIRMED'
      and public.whatsapp_phone_digits_v1(i.phone_e164) = recipient.phone
      and p.communication_class = 'TRANSACTIONAL'
      and p.effective_from <= now()
    order by p.effective_from desc, p.created_at desc, (p.consent_status = 'OPTED_IN')
    limit 1
  ) latest
  where latest.consent_status = 'OPTED_IN'
    and (latest.effective_until is null or latest.effective_until > now())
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
revoke all on function public.whatsapp_order_notice_target_v1(uuid, text) from public, anon, authenticated;
grant execute on function public.whatsapp_order_notice_target_v1(uuid, text) to service_role;

comment on function public.whatsapp_order_notice_target_v1(uuid, text) is
  'Recipient and wording facts for an automatic WhatsApp order notice, or the reason it may not be sent.';

commit;
