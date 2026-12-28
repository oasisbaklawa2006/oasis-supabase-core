-- Staff alerts for inbound WhatsApp messages (database part).
--
-- A new inbound message queues one alert per on-duty person, so staff hear about
-- it without opening Central. Nothing is sent by this migration: a sender must
-- claim the queue. With no recipients configured, nothing is queued.
-- Scheduling is deliberately not part of a migration.

create table public.staff_alert_recipients (
  id uuid primary key default gen_random_uuid(),
  display_name text not null check (length(btrim(display_name)) between 1 and 80),
  phone_e164 text not null unique check (phone_e164 ~ '^\+[1-9][0-9]{7,14}$'),
  is_manager boolean not null default false,
  -- India time. Both null means always on duty; from > to spans midnight.
  duty_from time,
  duty_to time,
  active boolean not null default true,
  set_by uuid,
  set_at timestamptz not null default statement_timestamp(),
  check ((duty_from is null) = (duty_to is null))
);

create table public.staff_alert_outbox (
  id uuid primary key default gen_random_uuid(),
  kind text not null check (kind in ('new_message', 'unclaimed')),
  recipient_id uuid not null references public.staff_alert_recipients(id) on delete cascade,
  inbound_message_id uuid not null references public.whatsapp_inbound_messages(id) on delete cascade,
  customer_label text not null,
  message_at timestamptz not null,
  dedupe_key text not null unique,
  status text not null default 'pending'
    check (status in ('pending', 'sending', 'sent', 'failed', 'unknown', 'expired')),
  attempt_count integer not null default 0,
  next_attempt_at timestamptz not null default statement_timestamp(),
  lease_token uuid,
  lease_expires_at timestamptz,
  provider_message_id text,
  last_error_code text,
  created_at timestamptz not null default statement_timestamp(),
  sent_at timestamptz
);
create index staff_alert_outbox_due on public.staff_alert_outbox (next_attempt_at) where status = 'pending';

alter table public.staff_alert_recipients enable row level security;
alter table public.staff_alert_outbox enable row level security;
revoke all on public.staff_alert_recipients, public.staff_alert_outbox
  from public, anon, authenticated, service_role;

-- Last ten digits, so +91 98..., 9198... and 98... are the same person.
create function public.staff_alert_phone_key(p_phone text)
returns text language sql immutable set search_path = '' as $$
  select right(regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g'), 10);
$$;

create function public.staff_alert_on_duty(p_from time, p_to time, p_at timestamptz)
returns boolean language sql stable set search_path = '' as $$
  select case
    when p_from is null then true
    when p_from <= p_to then (p_at at time zone 'Asia/Kolkata')::time between p_from and p_to
    else (p_at at time zone 'Asia/Kolkata')::time >= p_from
      or (p_at at time zone 'Asia/Kolkata')::time <= p_to
  end;
$$;

create function public.enqueue_new_message_staff_alert()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  v_key text := public.staff_alert_phone_key(new.sender_phone);
begin
  -- Staff writing to the business number must not alert other staff.
  if exists (select 1 from public.staff_alert_recipients r
             where public.staff_alert_phone_key(r.phone_e164) = v_key) then
    return null;
  end if;
  with active as (
    select r.* from public.staff_alert_recipients r where r.active
  ), on_duty as (
    select a.id from active a
    where public.staff_alert_on_duty(a.duty_from, a.duty_to, statement_timestamp())
  ), chosen as (
    select id from on_duty
    union all
    -- Nobody on duty: the managers still hear about it.
    select a.id from active a where a.is_manager and not exists (select 1 from on_duty)
  )
  insert into public.staff_alert_outbox
    (kind, recipient_id, inbound_message_id, customer_label, message_at, dedupe_key)
  select 'new_message', c.id, new.id,
         left(coalesce(nullif(btrim(new.sender_name), ''), 'Customer') || ' (' || new.sender_phone || ')', 120),
         new.received_at,
         -- One alert per customer and person in ten minutes, however many messages arrive.
         'new:' || c.id || ':' || v_key || ':' || floor(extract(epoch from statement_timestamp()) / 600)::bigint
  from chosen c
  on conflict (dedupe_key) do nothing;
  return null;
exception when others then
  -- An alert problem must never stop a customer message from being stored.
  raise warning 'staff alert not queued: %', sqlstate;
  return null;
end;
$$;

create trigger staff_alert_on_inbound_message
after insert on public.whatsapp_inbound_messages
for each row execute function public.enqueue_new_message_staff_alert();

-- Managers are told when nobody has replied to or taken a message after 15 minutes.
create function public.enqueue_unclaimed_staff_alerts_v1()
returns integer language plpgsql security definer set search_path = '' as $$
declare
  v_count integer;
begin
  insert into public.staff_alert_outbox
    (kind, recipient_id, inbound_message_id, customer_label, message_at, dedupe_key)
  select distinct on (m.id, r.id)
         'unclaimed', r.id, m.id, o.customer_label, o.message_at, 'unclaimed:' || r.id || ':' || m.id
  from public.staff_alert_outbox o
  join public.whatsapp_inbound_messages m on m.id = o.inbound_message_id
  join public.staff_alert_recipients r on r.active and r.is_manager
  where o.kind = 'new_message'
    and o.created_at <= statement_timestamp() - interval '15 minutes'
    and o.created_at > statement_timestamp() - interval '2 hours'
    and not exists (
      select 1 from public.whatsapp_operator_reply_outbox reply
      where public.staff_alert_phone_key(reply.recipient_phone_e164) = public.staff_alert_phone_key(m.sender_phone)
        and reply.created_at >= o.created_at and reply.status <> 'CANCELLED'
    )
    and not exists (
      select 1 from public.whatsapp_communication_cases c
      join public.whatsapp_message_packets p on p.id = c.packet_id
      join public.whatsapp_contacts contact on contact.id = p.contact_id
      where public.staff_alert_phone_key(contact.phone_number) = public.staff_alert_phone_key(m.sender_phone)
        and c.accountable_owner_id is not null and c.updated_at >= o.created_at
    )
  on conflict (dedupe_key) do nothing;
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

create function public.claim_staff_alerts_v1(p_limit integer default 20)
returns table (alert_id uuid, lease_token uuid, kind text, phone_e164 text,
               customer_label text, message_at timestamptz)
language plpgsql security definer set search_path = '' as $$
#variable_conflict use_column
begin
  -- A send that never reported back may have reached the phone: do not repeat it.
  update public.staff_alert_outbox set status = 'unknown', lease_token = null
  where status = 'sending' and lease_expires_at < statement_timestamp();
  -- A late alert is noise; the escalation covers messages still unhandled.
  update public.staff_alert_outbox set status = 'expired'
  where status = 'pending' and created_at < statement_timestamp() - interval '1 hour';

  return query
  with due as (
    select o.id from public.staff_alert_outbox o
    join public.staff_alert_recipients r on r.id = o.recipient_id and r.active
    where o.status = 'pending' and o.next_attempt_at <= statement_timestamp()
    order by o.created_at
    for update of o skip locked
    limit greatest(1, least(coalesce(p_limit, 20), 50))
  ), claimed as (
    update public.staff_alert_outbox o
    set status = 'sending', lease_token = gen_random_uuid(),
        lease_expires_at = statement_timestamp() + interval '2 minutes',
        attempt_count = o.attempt_count + 1
    from due where o.id = due.id
    returning o.*
  )
  select c.id, c.lease_token, c.kind, r.phone_e164, c.customer_label, c.message_at
  from claimed c join public.staff_alert_recipients r on r.id = c.recipient_id;
end;
$$;

create function public.complete_staff_alert_v1(
  p_alert_id uuid, p_lease_token uuid, p_outcome text,
  p_provider_message_id text default null, p_error_code text default null)
returns boolean language plpgsql security definer set search_path = '' as $$
begin
  if p_outcome is null or p_outcome not in ('sent', 'retry', 'failed', 'unknown') then
    raise exception 'STAFF_ALERT_OUTCOME_INVALID' using errcode = '22023';
  end if;
  update public.staff_alert_outbox set
    status = case
      when p_outcome = 'retry' and attempt_count < 3 then 'pending'
      when p_outcome = 'retry' then 'failed'
      else p_outcome end,
    next_attempt_at = statement_timestamp() + interval '1 minute',
    provider_message_id = p_provider_message_id,
    last_error_code = left(p_error_code, 120),
    sent_at = case when p_outcome = 'sent' then statement_timestamp() end,
    lease_token = null, lease_expires_at = null
  where id = p_alert_id and status = 'sending' and lease_token = p_lease_token;
  return found;
end;
$$;

create function public.set_staff_alert_recipient_v1(
  p_display_name text, p_phone_e164 text, p_is_manager boolean default false,
  p_duty_from time default null, p_duty_to time default null, p_active boolean default true)
returns uuid language plpgsql security definer set search_path = '' as $$
declare
  v_id uuid;
begin
  if not public.is_ops_triage_admin_v1() then
    raise exception 'STAFF_ALERT_FORBIDDEN' using errcode = '42501';
  end if;
  insert into public.staff_alert_recipients as r
    (display_name, phone_e164, is_manager, duty_from, duty_to, active, set_by)
  values (btrim(p_display_name), p_phone_e164, coalesce(p_is_manager, false),
          p_duty_from, p_duty_to, coalesce(p_active, true), auth.uid())
  on conflict (phone_e164) do update set
    display_name = excluded.display_name, is_manager = excluded.is_manager,
    duty_from = excluded.duty_from, duty_to = excluded.duty_to, active = excluded.active,
    set_by = excluded.set_by, set_at = statement_timestamp()
  returning r.id into v_id;
  return v_id;
end;
$$;

create function public.list_staff_alert_recipients_v1()
returns setof public.staff_alert_recipients
language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.is_ops_triage_admin_v1() then
    raise exception 'STAFF_ALERT_FORBIDDEN' using errcode = '42501';
  end if;
  return query select * from public.staff_alert_recipients order by display_name;
end;
$$;

revoke all on function
  public.staff_alert_phone_key(text),
  public.staff_alert_on_duty(time, time, timestamptz),
  public.enqueue_new_message_staff_alert(),
  public.enqueue_unclaimed_staff_alerts_v1(),
  public.claim_staff_alerts_v1(integer),
  public.complete_staff_alert_v1(uuid, uuid, text, text, text),
  public.set_staff_alert_recipient_v1(text, text, boolean, time, time, boolean),
  public.list_staff_alert_recipients_v1()
from public, anon, authenticated, service_role;
grant execute on function
  public.enqueue_unclaimed_staff_alerts_v1(),
  public.claim_staff_alerts_v1(integer),
  public.complete_staff_alert_v1(uuid, uuid, text, text, text)
to service_role;
grant execute on function
  public.set_staff_alert_recipient_v1(text, text, boolean, time, time, boolean),
  public.list_staff_alert_recipients_v1()
to authenticated;
