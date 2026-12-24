-- Staff side of the support conversation. Buyers can already read and post messages on their own tickets
-- (20261208100000), but no staff function could answer them. Closed tickets stay closed.

create or replace function public.staff_support_messages_v1(p_ticket_id uuid)
returns table (message_id uuid, author_kind text, author_name text, body text, created_at timestamptz)
language plpgsql stable security definer set search_path to ''
as $$
begin
  if auth.uid() is null or not public.is_support_ticket_queue_operator(auth.uid()) then
    raise exception 'SUPPORT_STAFF_REQUIRED' using errcode = '42501';
  end if;
  if p_ticket_id is null or not exists (select 1 from public.support_tickets t where t.id = p_ticket_id) then
    raise exception 'SUPPORT_TICKET_NOT_FOUND' using errcode = 'P0002';
  end if;
  return query
  select m.id, m.author_kind, coalesce(nullif(btrim(p.full_name), ''), case m.author_kind when 'staff' then 'Oasis' else 'Customer' end),
    m.body, m.created_at
  from public.support_ticket_messages m
  left join public.profiles p on p.id = m.author_user_id
  where m.ticket_id = p_ticket_id
  order by m.created_at, m.id;
end $$;

-- One row per open ticket that has messages, so the queue can show who is waiting for an answer.
create or replace function public.staff_support_waiting_v1()
returns table (ticket_id uuid, message_count bigint, last_author_kind text, last_message_at timestamptz)
language plpgsql stable security definer set search_path to ''
as $$
begin
  if auth.uid() is null or not public.is_support_ticket_queue_operator(auth.uid()) then
    raise exception 'SUPPORT_STAFF_REQUIRED' using errcode = '42501';
  end if;
  return query
  select m.ticket_id, count(*), (array_agg(m.author_kind order by m.created_at desc, m.id desc))[1], max(m.created_at)
  from public.support_ticket_messages m
  join public.support_tickets t on t.id = m.ticket_id
  where lower(coalesce(t.status, '')) not in ('resolved', 'closed', 'rejected', 'cancelled', 'canceled')
  group by m.ticket_id;
end $$;

create or replace function public.staff_support_post_message_v1(p_ticket_id uuid, p_body text, p_idempotency_key text)
returns table (message_id uuid, is_duplicate_submission boolean)
language plpgsql security definer set search_path to ''
as $$
declare
  v_uid uuid := auth.uid();
  v_body text := btrim(coalesce(p_body, ''));
  v_key text := btrim(coalesce(p_idempotency_key, ''));
  v_ticket public.support_tickets%rowtype;
  v_existing public.support_ticket_messages%rowtype;
  v_new uuid;
begin
  if v_uid is null or not public.is_support_ticket_queue_operator(v_uid) then
    raise exception 'SUPPORT_STAFF_REQUIRED' using errcode = '42501';
  end if;
  if v_key = '' or length(v_key) > 200 then
    raise exception 'SUPPORT_MESSAGE_IDEMPOTENCY_KEY_REQUIRED' using errcode = '22023';
  end if;
  if length(v_body) < 1 or length(v_body) > 4000 or v_body ~ '[\x01-\x08\x0b\x0c\x0e-\x1f\x7f]' then
    raise exception 'SUPPORT_MESSAGE_INVALID' using errcode = '22023';
  end if;
  -- The row lock serialises retries and stops a reply landing on a ticket that is being closed.
  select * into v_ticket from public.support_tickets t where t.id = p_ticket_id for update;
  if not found then
    raise exception 'SUPPORT_TICKET_NOT_FOUND' using errcode = 'P0002';
  end if;
  select * into v_existing from public.support_ticket_messages m
   where m.ticket_id = p_ticket_id and m.author_user_id = v_uid and m.idempotency_key = v_key;
  if found then
    if v_existing.body is distinct from v_body then
      raise exception 'SUPPORT_MESSAGE_IDEMPOTENCY_CONFLICT' using errcode = 'P0001';
    end if;
    return query select v_existing.id, true;
    return;
  end if;
  if lower(coalesce(v_ticket.status, '')) in ('resolved', 'closed', 'rejected', 'cancelled', 'canceled') then
    raise exception 'SUPPORT_TICKET_CLOSED' using errcode = '22023';
  end if;
  insert into public.support_ticket_messages (ticket_id, company_id, author_user_id, author_kind, body, idempotency_key)
  values (p_ticket_id, v_ticket.company_id, v_uid, 'staff', v_body, v_key)
  returning id into v_new;
  update public.support_tickets t
     set sla_first_response_at = coalesce(t.sla_first_response_at, now()), updated_at = now()
   where t.id = p_ticket_id;
  return query select v_new, false;
end $$;

revoke all on function public.staff_support_messages_v1(uuid) from public, anon;
revoke all on function public.staff_support_waiting_v1() from public, anon;
revoke all on function public.staff_support_post_message_v1(uuid, text, text) from public, anon;
grant execute on function public.staff_support_messages_v1(uuid) to authenticated;
grant execute on function public.staff_support_waiting_v1() to authenticated;
grant execute on function public.staff_support_post_message_v1(uuid, text, text) to authenticated;
