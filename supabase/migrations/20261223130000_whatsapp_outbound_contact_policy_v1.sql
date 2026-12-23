-- Server-side contact policy for every governed WhatsApp send.
--   1. An opted-out contact receives nothing, templates included.
--   2. Free-form text or media is allowed only within 24 hours of the contact's
--      latest inbound message. Approved templates are exempt from the window.
-- Enforced when a reply is queued and again when a worker claims it, because a
-- queued reply can outlive the window or the contact's consent.
-- Contract coverage: supabase/tests/20261223130000_whatsapp_outbound_contact_policy_v1.sql
-- rollback-plan: forward migration dropping the two triggers and restoring the
-- 20261203090000 definition of claim_whatsapp_operator_reply. Keep the ledger.
begin;

-- whatsapp_communication_preferences is keyed to a case identity, which does not
-- exist yet when a customer texts STOP. This ledger is keyed to the contact.
create table public.whatsapp_contact_consent_events (
  id bigint generated always as identity primary key,
  contact_id uuid not null references public.whatsapp_contacts(id) on delete restrict,
  consent_status text not null check (consent_status in ('OPTED_OUT', 'OPTED_IN')),
  source text not null check (source in ('CUSTOMER_KEYWORD', 'STAFF')),
  source_message_id uuid unique references public.whatsapp_messages(id) on delete restrict,
  recorded_by uuid references public.users(id) on delete restrict,
  reason text not null check (length(btrim(reason)) between 1 and 500),
  occurred_at timestamptz not null,
  created_at timestamptz not null default statement_timestamp(),
  constraint whatsapp_contact_consent_events_source_shape check (
    (source = 'CUSTOMER_KEYWORD' and source_message_id is not null and recorded_by is null)
    or (source = 'STAFF' and source_message_id is null and recorded_by is not null)
  )
);
create index whatsapp_contact_consent_events_latest_idx
  on public.whatsapp_contact_consent_events (contact_id, occurred_at desc, id desc);

alter table public.whatsapp_contact_consent_events enable row level security;
revoke all on table public.whatsapp_contact_consent_events from public, anon, authenticated, service_role;
grant select on table public.whatsapp_contact_consent_events to authenticated, service_role;
create policy whatsapp_contact_consent_events_read
  on public.whatsapp_contact_consent_events for select to authenticated
  using (public.has_whatsapp_permission('wa.intake.read'));
create trigger whatsapp_contact_consent_events_no_mutation
  before update or delete on public.whatsapp_contact_consent_events
  for each row execute function public.prevent_whatsapp_lifecycle_evidence_mutation();

-- Whole-message match only: "stop the cashew order" is an order instruction.
create function public.whatsapp_consent_keyword_v1(p_content text)
returns text
language sql
immutable
set search_path = pg_catalog
as $$
  select case
    when k in ('STOP', 'STOP ALL', 'STOPALL', 'UNSUBSCRIBE', 'OPT OUT', 'OPTOUT') then 'OPTED_OUT'
    when k in ('START', 'UNSTOP', 'SUBSCRIBE', 'OPT IN', 'OPTIN') then 'OPTED_IN'
  end
  from (
    select btrim(regexp_replace(upper(left(coalesce(p_content, ''), 64)), '[^A-Z0-9]+', ' ', 'g')) as k
    where length(coalesce(p_content, '')) <= 64
      -- Letters outside A-Z would be stripped and could leave a false keyword.
      and coalesce(p_content, '') !~ '[^[:ascii:]]'
  ) normalised
$$;

-- whatsapp_messages stores UTC in timestamp-without-time-zone columns. A sender
-- clock running ahead must not extend the window past the time Core saw it.
create function public.whatsapp_inbound_message_at_v1(p_message_timestamp timestamp, p_created_at timestamp)
returns timestamptz
language sql
immutable
set search_path = pg_catalog
as $$
  select least(coalesce(p_message_timestamp, p_created_at), coalesce(p_created_at, p_message_timestamp)) at time zone 'UTC'
$$;

create function public.whatsapp_capture_contact_consent_keyword()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, public, pg_temp
as $$
declare
  v_status text := public.whatsapp_consent_keyword_v1(new.content);
begin
  if v_status is null then
    return null;
  end if;
  insert into public.whatsapp_contact_consent_events(
    contact_id, consent_status, source, source_message_id, reason, occurred_at
  ) values (
    new.contact_id, v_status, 'CUSTOMER_KEYWORD', new.id, 'Customer keyword message',
    coalesce(public.whatsapp_inbound_message_at_v1(new.message_timestamp, new.created_at), statement_timestamp())
  )
  on conflict (source_message_id) do nothing;
  return null;
end;
$$;
create trigger whatsapp_messages_capture_contact_consent
  after insert on public.whatsapp_messages
  for each row when (new.direction = 'inbound')
  execute function public.whatsapp_capture_contact_consent_keyword();

-- Honour keywords customers have already sent.
insert into public.whatsapp_contact_consent_events(
  contact_id, consent_status, source, source_message_id, reason, occurred_at
)
select m.contact_id, public.whatsapp_consent_keyword_v1(m.content), 'CUSTOMER_KEYWORD', m.id,
  'Customer keyword message (recorded from history)',
  coalesce(public.whatsapp_inbound_message_at_v1(m.message_timestamp, m.created_at), statement_timestamp())
from public.whatsapp_messages m
where m.direction = 'inbound' and public.whatsapp_consent_keyword_v1(m.content) is not null
on conflict (source_message_id) do nothing;

-- Phones are stored with and without '+' and country code.
create function public.whatsapp_phone_digits_v1(p_phone text)
returns text
language sql
immutable
set search_path = pg_catalog
as $$
  select case when length(d) = 10 then '91' || d else nullif(d, '') end
  from (select regexp_replace(coalesce(p_phone, ''), '\D', '', 'g') as d) digits
$$;

-- Consent and the 24-hour window belong to the phone, so every contact row that
-- holds the same number counts. The latest event wins; on a tie the opt-out wins.
create function public.whatsapp_contact_policy_v1(p_contact_id uuid)
returns table (opted_out boolean, opted_out_at timestamptz, window_expires_at timestamptz)
language sql
stable
security definer
set search_path = pg_catalog, public, pg_temp
as $$
  with same_phone as (
    select c.id, public.whatsapp_phone_digits_v1(c.phone_number) as digits
    from public.whatsapp_contacts c
    join public.whatsapp_contacts t on t.id = p_contact_id
    where c.id = t.id
      or public.whatsapp_phone_digits_v1(c.phone_number) = public.whatsapp_phone_digits_v1(t.phone_number)
  ), latest_consent as (
    select e.consent_status, e.occurred_at
    from public.whatsapp_contact_consent_events e
    where e.contact_id in (select id from same_phone)
    order by e.occurred_at desc, (e.consent_status = 'OPTED_OUT') desc, e.id desc
    limit 1
  ), case_opt_out as (
    -- A case-level SERVICE opt-out for the same phone counts as well.
    select max(current_preference.effective_from) as at
    from public.whatsapp_case_identities i
    cross join lateral (
      select p.consent_status, p.effective_from
      from public.whatsapp_communication_preferences p
      where p.identity_id = i.id and p.communication_class = 'SERVICE'
        and p.effective_from <= statement_timestamp()
        and (p.effective_until is null or p.effective_until > statement_timestamp())
      order by p.effective_from desc, p.created_at desc
      limit 1
    ) current_preference
    where public.whatsapp_phone_digits_v1(i.phone_e164) in (select digits from same_phone)
      and current_preference.consent_status = 'OPTED_OUT'
  ), last_inbound as (
    select max(public.whatsapp_inbound_message_at_v1(m.message_timestamp, m.created_at)) as at
    from public.whatsapp_messages m
    where m.contact_id in (select id from same_phone) and m.direction = 'inbound'
  )
  select
    coalesce((select consent_status = 'OPTED_OUT' from latest_consent), false)
      or (select at from case_opt_out) is not null,
    greatest(
      (select occurred_at from latest_consent where consent_status = 'OPTED_OUT'),
      (select at from case_opt_out)
    ),
    (select at from last_inbound) + interval '24 hours'
$$;

create function public.whatsapp_contact_send_block_v1(p_contact_id uuid, p_message_type text)
returns text
language sql
stable
security definer
set search_path = pg_catalog, public, pg_temp
as $$
  select case
    when p.opted_out then 'WA_CONTACT_OPTED_OUT'
    when upper(coalesce(p_message_type, 'TEXT')) <> 'TEMPLATE'
      and coalesce(p.window_expires_at <= statement_timestamp(), true) then 'WA_SERVICE_WINDOW_CLOSED'
  end
  from public.whatsapp_contact_policy_v1(p_contact_id) p
$$;

create function public.guard_whatsapp_outbound_contact_policy()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, public, pg_temp
as $$
declare
  v_block text;
begin
  -- An idempotent replay returns the existing row and never sends again.
  if new.status <> 'QUEUED' or exists (
    select 1 from public.whatsapp_operator_reply_outbox r
    where r.packet_id = new.packet_id and r.idempotency_key = new.idempotency_key
  ) then
    return new;
  end if;
  v_block := public.whatsapp_contact_send_block_v1(new.contact_id, new.message_type);
  if v_block is null then
    return new;
  end if;
  if new.message_origin = 'AUTONOMOUS' then
    -- Raising here would roll back the packet processing that asked for the
    -- receipt, so the reply is kept as evidence and can never be claimed.
    new.status := 'QUARANTINED';
    new.quarantine_reason := v_block;
    new.quarantined_at := statement_timestamp();
    new.quarantine_evidence := jsonb_build_object('disposition', 'DO_NOT_SEND', 'policy', v_block);
    new.next_attempt_at := 'infinity'::timestamptz;
    return new;
  end if;
  raise exception '%', v_block using errcode = 'P0001';
end;
$$;
create trigger wa7_outbound_contact_policy
  before insert on public.whatsapp_operator_reply_outbox
  for each row execute function public.guard_whatsapp_outbound_contact_policy();

create or replace function public.claim_whatsapp_operator_reply(
  p_worker_id text,
  p_reply_id uuid default null,
  p_lease_seconds integer default 60
)
returns public.whatsapp_operator_reply_outbox
language plpgsql
security definer
set search_path = pg_catalog, public, pg_temp
as $$
declare
  v_result public.whatsapp_operator_reply_outbox%rowtype;
  v_worker text := left(btrim(coalesce(p_worker_id, '')), 120);
  v_lease integer := greatest(15, least(coalesce(p_lease_seconds, 60), 300));
  v_block text;
  v_automatic boolean;
begin
  if auth.uid() is not null then
    raise exception 'WA5_SERVICE_ROLE_REQUIRED';
  end if;
  if v_worker = '' then
    raise exception 'WA5_WORKER_ID_REQUIRED' using errcode = '22023';
  end if;

  loop
    select o.* into v_result
    from public.whatsapp_operator_reply_outbox o
    where (
      (
        o.status in ('QUEUED', 'FAILED_RETRYABLE')
        and o.next_attempt_at <= statement_timestamp()
      ) or (
        o.status = 'SENDING'
        and o.lease_expires_at <= statement_timestamp()
        and o.provider_send_lease_token is null
      )
    )
      and (p_reply_id is null or o.id = p_reply_id)
    order by o.created_at
    for update skip locked
    limit 1;

    if not found then
      return null;
    end if;

    v_block := public.whatsapp_contact_send_block_v1(v_result.contact_id, v_result.message_type);
    exit when v_block is null;

    -- The window closed or the contact opted out while this reply waited. As at
    -- queue time, a staff reply fails visibly and an automatic one is quarantined.
    v_automatic := v_result.message_origin = 'AUTONOMOUS';
    update public.whatsapp_operator_reply_outbox o
    set status = case when v_automatic then 'QUARANTINED' else 'FAILED_FINAL' end,
      quarantine_reason = case when v_automatic then v_block else o.quarantine_reason end,
      quarantined_at = case when v_automatic then statement_timestamp() else o.quarantined_at end,
      quarantine_evidence = case when v_automatic
        then jsonb_build_object('disposition', 'DO_NOT_SEND', 'policy', v_block) else o.quarantine_evidence end,
      next_attempt_at = 'infinity'::timestamptz,
      lease_token = null, lease_expires_at = null,
      last_error_code = v_block, last_error_detail = 'Blocked by contact policy before send',
      updated_at = statement_timestamp()
    where o.id = v_result.id;
    insert into public.whatsapp_operator_reply_events(reply_id, event_type, evidence)
    values (v_result.id, 'BLOCKED_BY_CONTACT_POLICY', jsonb_build_object(
      'error_code', v_block, 'worker_id', v_worker, 'message_origin', v_result.message_origin
    ));
  end loop;

  update public.whatsapp_operator_reply_outbox o
  set
    status = 'SENDING',
    attempt_count = o.attempt_count + 1,
    lease_token = gen_random_uuid(),
    provider_send_lease_token = null,
    lease_expires_at = statement_timestamp() + make_interval(secs => v_lease),
    updated_at = statement_timestamp()
  where o.id = v_result.id
  returning o.* into v_result;

  insert into public.whatsapp_operator_reply_events(reply_id, event_type, evidence)
  values (
    v_result.id,
    'CLAIMED',
    jsonb_build_object(
      'worker_id', v_worker,
      'attempt', v_result.attempt_count,
      'lease_token', v_result.lease_token,
      'message_origin', v_result.message_origin
    )
  );

  return v_result;
end;
$$;

-- Inbox read model for the composer.
create function public.get_whatsapp_reply_policy_v1(p_contact_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare
  v_policy record;
begin
  if not public.has_whatsapp_permission('wa.intake.read') then
    raise exception 'WA_INTAKE_READ_REQUIRED' using errcode = '42501';
  end if;
  if not exists (select 1 from public.whatsapp_contacts c where c.id = p_contact_id) then
    raise exception 'WA_CONTACT_NOT_FOUND' using errcode = 'P0002';
  end if;
  select * into v_policy from public.whatsapp_contact_policy_v1(p_contact_id);
  return jsonb_build_object(
    'contact_id', p_contact_id,
    'opted_out', v_policy.opted_out,
    'opted_out_at', v_policy.opted_out_at,
    'window_expires_at', v_policy.window_expires_at,
    'free_text_block', public.whatsapp_contact_send_block_v1(p_contact_id, 'TEXT')
  );
end;
$$;

-- Any reply sender may record that a customer asked to stop. Reversing it needs
-- the same authority as commercial disclosure, plus a reason.
create function public.record_whatsapp_contact_consent_v1(
  p_contact_id uuid, p_consent_status text, p_reason text
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare
  v_status text := upper(btrim(coalesce(p_consent_status, '')));
  v_reason text := btrim(coalesce(p_reason, ''));
begin
  if v_status not in ('OPTED_OUT', 'OPTED_IN') then
    raise exception 'WA_CONSENT_STATUS_INVALID' using errcode = '22023';
  end if;
  if not public.has_whatsapp_permission(
    case v_status when 'OPTED_OUT' then 'wa.reply.send' else 'wa.disclosure.authorize' end
  ) then
    raise exception 'WA_CONSENT_AUTHORITY_REQUIRED' using errcode = '42501';
  end if;
  if length(v_reason) not between 5 and 500 then
    raise exception 'WA_CONSENT_REASON_REQUIRED' using errcode = '22023';
  end if;
  if not exists (select 1 from public.whatsapp_contacts c where c.id = p_contact_id) then
    raise exception 'WA_CONTACT_NOT_FOUND' using errcode = 'P0002';
  end if;
  insert into public.whatsapp_contact_consent_events(
    contact_id, consent_status, source, recorded_by, reason, occurred_at
  ) values (
    p_contact_id, v_status, 'STAFF', auth.uid(), v_reason, clock_timestamp()
  );
  return public.get_whatsapp_reply_policy_v1(p_contact_id);
end;
$$;

-- The legacy sender knows only a phone number. An unknown number has never
-- written to us, so free text to it is outside the window.
create function public.whatsapp_phone_send_block_v1(p_phone text)
returns text
language plpgsql
stable
security definer
set search_path = pg_catalog, public, pg_temp
as $$
declare
  v_contact_id uuid;
begin
  select c.id into v_contact_id
  from public.whatsapp_contacts c
  where public.whatsapp_phone_digits_v1(c.phone_number) = public.whatsapp_phone_digits_v1(p_phone)
  limit 1;
  if v_contact_id is null then
    return 'WA_SERVICE_WINDOW_CLOSED';
  end if;
  return public.whatsapp_contact_send_block_v1(v_contact_id, 'TEXT');
end;
$$;

revoke all on function
  public.whatsapp_consent_keyword_v1(text),
  public.whatsapp_inbound_message_at_v1(timestamp, timestamp),
  public.whatsapp_capture_contact_consent_keyword(),
  public.whatsapp_phone_digits_v1(text),
  public.whatsapp_contact_policy_v1(uuid),
  public.whatsapp_contact_send_block_v1(uuid, text),
  public.guard_whatsapp_outbound_contact_policy(),
  public.claim_whatsapp_operator_reply(text, uuid, integer),
  public.get_whatsapp_reply_policy_v1(uuid),
  public.record_whatsapp_contact_consent_v1(uuid, text, text),
  public.whatsapp_phone_send_block_v1(text)
from public, anon, authenticated, service_role;
grant execute on function public.claim_whatsapp_operator_reply(text, uuid, integer) to service_role;
grant execute on function public.whatsapp_phone_send_block_v1(text) to service_role;
grant execute on function public.get_whatsapp_reply_policy_v1(uuid) to authenticated;
grant execute on function public.record_whatsapp_contact_consent_v1(uuid, text, text) to authenticated;

comment on table public.whatsapp_contact_consent_events is
  'Append-only WhatsApp opt-out and opt-in ledger. The latest event for a phone number wins.';
comment on function public.claim_whatsapp_operator_reply(text, uuid, integer) is
  'Exclusive claim; re-checks contact policy, and expired leases are recoverable only before durable provider send start.';

commit;
