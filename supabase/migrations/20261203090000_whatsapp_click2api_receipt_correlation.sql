-- Record Click2API HTTP acceptance and bind signed queue-to-wamid callbacks.
-- Existing outbox rows and audit events receive no backfill.
create function public.complete_click2api_whatsapp_operator_reply(
  p_reply_id uuid,
  p_lease_token uuid,
  p_provider_message_id text,
  p_http_status integer
)
returns public.whatsapp_operator_reply_outbox
language plpgsql
security definer
set search_path = pg_catalog, public, pg_temp
as $$
declare
  v_result public.whatsapp_operator_reply_outbox%rowtype;
begin
  if auth.uid() is not null then
    raise exception 'WA5_SERVICE_ROLE_REQUIRED';
  end if;
  if p_http_status is null or p_http_status not between 200 and 299 then
    raise exception 'WA5_INVALID_ACCEPTANCE_HTTP_STATUS';
  end if;
  update public.whatsapp_operator_reply_outbox
  set
    status = 'ACCEPTED',
    provider = 'click2api',
    provider_message_id = btrim(p_provider_message_id),
    accepted_at = statement_timestamp(),
    lease_token = null,
    lease_expires_at = null,
    last_error_code = null,
    last_error_detail = null,
    updated_at = statement_timestamp()
  where id = p_reply_id
    and status = 'SENDING'
    and lease_token = p_lease_token
    and lease_expires_at > statement_timestamp()
  returning * into v_result;
  if not found then
    raise exception 'WA5_STALE_OR_INVALID_LEASE';
  end if;
  insert into public.whatsapp_operator_reply_events(reply_id, event_type, evidence)
  values (
    v_result.id,
    'PROVIDER_ACCEPTED',
    jsonb_build_object(
      'provider', 'click2api',
      'provider_http_status', p_http_status,
      'provider_message_id', p_provider_message_id,
      'message_origin', v_result.message_origin
    )
  );
  return v_result;
end;
$$;

revoke all on function public.complete_click2api_whatsapp_operator_reply(uuid, uuid, text, integer) from public, anon, authenticated;
grant execute on function public.complete_click2api_whatsapp_operator_reply(uuid, uuid, text, integer) to service_role;

create table public.whatsapp_click2api_reply_receipt_ids (
  reply_id uuid primary key references public.whatsapp_operator_reply_outbox(id) on delete cascade,
  wamid text not null unique
);
alter table public.whatsapp_click2api_reply_receipt_ids enable row level security;
revoke all on table public.whatsapp_click2api_reply_receipt_ids from public, anon, authenticated, service_role;

create function public.persist_whatsapp_operator_reply_correlated_status(
  p_provider_message_id text,
  p_status text,
  p_evidence jsonb,
  p_click2api_queue_id text
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, pg_temp
as $$
declare
  v_message_id text := btrim(p_provider_message_id);
  v_reply_id uuid;
  v_bound_wamid text;
  v_queue_key text;
begin
  if auth.uid() is not null then
    raise exception 'WA5_SERVICE_ROLE_REQUIRED';
  end if;
  if v_message_id is null or v_message_id !~ '^wamid\.[A-Za-z0-9+/=_-]{1,122}$' then
    return jsonb_build_object('matched', false, 'updated', false, 'status', null);
  end if;
  if p_click2api_queue_id is not null then
    if p_click2api_queue_id !~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' then
      return jsonb_build_object('matched', false, 'updated', false, 'status', null);
    end if;
    -- Only bind aliases to positively accepted Click2API sends on receipt
    -- of a newly authenticated, exact provider bridge. No historical backfill.
    -- Older ACCEPTED replies are eligible; terminal failed/quarantined rows
    -- are never eligible for a new alias.
    select reply.id into v_reply_id
    from public.whatsapp_operator_reply_outbox as reply
    where reply.provider_message_id = p_click2api_queue_id
      and reply.provider = 'click2api'
      and reply.status in ('ACCEPTED', 'DELIVERED', 'READ')
      and reply.accepted_at is not null
      and exists (
        select 1 from public.whatsapp_operator_reply_events as event
        where event.reply_id = reply.id and event.event_type = 'PROVIDER_ACCEPTED'
      )
    for update of reply;

    if v_reply_id is not null then
      -- When the provider supplies both identifiers, refuse to bind one
      -- send's queue ID to a direct ID already owned by another send.
      if exists (
        select 1 from public.whatsapp_operator_reply_outbox as reply
        where reply.provider_message_id = v_message_id and reply.id <> v_reply_id
      ) then
        return jsonb_build_object('matched', false, 'updated', false, 'status', null);
      end if;
      insert into public.whatsapp_click2api_reply_receipt_ids (reply_id, wamid)
      values (v_reply_id, v_message_id)
      on conflict do nothing;

      select receipt.wamid into v_bound_wamid
      from public.whatsapp_click2api_reply_receipt_ids as receipt
      where receipt.reply_id = v_reply_id;
      if v_bound_wamid is distinct from v_message_id then
        return jsonb_build_object('matched', false, 'updated', false, 'status', null);
      end if;
    end if;
  end if;

  select reply.provider_message_id into v_queue_key
  from public.whatsapp_click2api_reply_receipt_ids as receipt
  join public.whatsapp_operator_reply_outbox as reply on reply.id = receipt.reply_id
  where receipt.wamid = v_message_id
    and (p_click2api_queue_id is null or reply.provider_message_id = p_click2api_queue_id);
  -- An explicit bridge must resolve to the supplied queue, never fall back
  -- to an unrelated direct wamid if that queue is unknown or mismatched.
  if p_click2api_queue_id is not null and v_queue_key is null then
    return jsonb_build_object('matched', false, 'updated', false, 'status', null);
  end if;
  if v_queue_key is not null and exists (
    select 1 from public.whatsapp_operator_reply_outbox as reply
    where reply.provider_message_id = v_message_id
  ) then
    return jsonb_build_object('matched', false, 'updated', false, 'status', null);
  end if;

  return public.persist_whatsapp_operator_reply_provider_status(
    coalesce(v_queue_key, v_message_id), p_status, p_evidence
  );
end;
$$;

revoke all on function public.persist_whatsapp_operator_reply_correlated_status(text, text, jsonb, text) from public, anon, authenticated;
grant execute on function public.persist_whatsapp_operator_reply_correlated_status(text, text, jsonb, text) to service_role;
