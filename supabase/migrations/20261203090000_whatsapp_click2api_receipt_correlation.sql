-- Record acceptance and both Click2API identifiers without historical backfill.
create table public.whatsapp_click2api_reply_receipt_ids (
  reply_id uuid primary key references public.whatsapp_operator_reply_outbox(id) on delete cascade,
  queue_id uuid not null unique,
  wamid text unique,
  check (wamid is null or wamid ~ '^wamid\.[A-Za-z0-9+/=_-]{1,122}$')
);
alter table public.whatsapp_click2api_reply_receipt_ids enable row level security;
revoke all on table public.whatsapp_click2api_reply_receipt_ids from public, anon, authenticated, service_role;

create function public.complete_click2api_whatsapp_operator_reply(
  p_reply_id uuid,
  p_lease_token uuid,
  p_provider_message_id text,
  p_http_status integer,
  p_click2api_queue_id uuid default null
)
returns public.whatsapp_operator_reply_outbox
language plpgsql
security definer
set search_path = pg_catalog, public, pg_temp
as $$
declare
  v_result public.whatsapp_operator_reply_outbox%rowtype;
  v_message_id text := btrim(p_provider_message_id);
  v_wamid text;
begin
  if auth.uid() is not null or coalesce(auth.jwt()->>'role','') <> 'service_role' then
    raise exception 'WA5_SERVICE_ROLE_REQUIRED';
  end if;
  if p_http_status is null or p_http_status not between 200 and 299 then
    raise exception 'WA5_INVALID_ACCEPTANCE_HTTP_STATUS';
  end if;
  if nullif(v_message_id, '') is null then
    raise exception 'WA_STATUS_PROVIDER_ID_MISSING';
  end if;
  if v_message_id ~ '^wamid\.[A-Za-z0-9+/=_-]{1,122}$' then
    v_wamid := v_message_id;
  end if;
  -- Serialize new acceptance and bridge binding across primary/alias namespaces.
  perform pg_advisory_xact_lock(hashtextextended('wa-click2api-receipt-identity-v1', 0));
  if exists (
    select 1 from public.whatsapp_operator_reply_outbox r
    where r.id <> p_reply_id
      and (r.provider_message_id = v_message_id
        or r.provider_message_id = p_click2api_queue_id::text)
  ) or exists (
    select 1 from public.whatsapp_click2api_reply_receipt_ids a
    where a.reply_id <> p_reply_id
      and (a.queue_id = p_click2api_queue_id
        or a.queue_id::text = v_message_id or a.wamid = v_message_id)
  ) then
    raise exception 'WA5_PROVIDER_ID_CONFLICT';
  end if;
  update public.whatsapp_operator_reply_outbox
  set status = 'ACCEPTED', provider = 'click2api',
    provider_message_id = v_message_id,
    accepted_at = statement_timestamp(),
    lease_token = null, lease_expires_at = null,
    last_error_code = null, last_error_detail = null,
    updated_at = statement_timestamp()
  where id = p_reply_id and status = 'SENDING'
    and lease_token = p_lease_token and lease_expires_at > statement_timestamp()
  returning * into v_result;
  if not found then
    raise exception 'WA5_STALE_OR_INVALID_LEASE';
  end if;
  if p_click2api_queue_id is not null then
    insert into public.whatsapp_click2api_reply_receipt_ids(reply_id, queue_id, wamid)
    values (v_result.id, p_click2api_queue_id, v_wamid);
  end if;
  insert into public.whatsapp_operator_reply_events(reply_id, event_type, evidence)
  values (v_result.id, 'PROVIDER_ACCEPTED', jsonb_build_object(
    'provider', 'click2api', 'provider_http_status', p_http_status,
    'provider_message_id', v_message_id, 'click2api_queue_id', p_click2api_queue_id,
    'wamid', v_wamid, 'message_origin', v_result.message_origin
  ));
  return v_result;
end;
$$;
revoke all on function public.complete_click2api_whatsapp_operator_reply(uuid, uuid, text, integer, uuid) from public, anon, authenticated;
grant execute on function public.complete_click2api_whatsapp_operator_reply(uuid, uuid, text, integer, uuid) to service_role;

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
  v_queue_id uuid;
  v_ids uuid[];
  v_reply public.whatsapp_operator_reply_outbox%rowtype;
  v_alias public.whatsapp_click2api_reply_receipt_ids%rowtype;
  v_unmatched jsonb := jsonb_build_object('matched', false, 'updated', false, 'status', null);
begin
  if auth.uid() is not null or coalesce(auth.jwt()->>'role','') <> 'service_role' then
    raise exception 'WA5_SERVICE_ROLE_REQUIRED';
  end if;
  if v_message_id is null then return v_unmatched; end if;
  if p_click2api_queue_id is not null then
    if p_click2api_queue_id !~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' then
      return v_unmatched;
    end if;
    v_queue_id := p_click2api_queue_id::uuid;
  end if;
  if v_message_id !~ '^wamid\.[A-Za-z0-9+/=_-]{1,122}$'
     and (v_queue_id is null or v_message_id <> v_queue_id::text) then
    return v_unmatched;
  end if;
  perform pg_advisory_xact_lock(hashtextextended('wa-click2api-receipt-identity-v1', 0));
  -- Explicit queues never fall back to an unrelated direct wamid.
  select array_agg(candidate.id) into v_ids
  from (
    select r.id from public.whatsapp_operator_reply_outbox r
    where r.provider_message_id = coalesce(v_queue_id::text, v_message_id)
    union
    select a.reply_id from public.whatsapp_click2api_reply_receipt_ids a
    where (v_queue_id is not null and a.queue_id = v_queue_id)
       or (v_queue_id is null and a.wamid = v_message_id)
  ) candidate;
  if coalesce(cardinality(v_ids), 0) <> 1 then return v_unmatched; end if;
  select * into v_reply from public.whatsapp_operator_reply_outbox
    where id = v_ids[1] for update;
  if not found then return v_unmatched; end if;
  if v_queue_id is not null then
    if v_reply.provider is distinct from 'click2api' then return v_unmatched; end if;
    select * into v_alias from public.whatsapp_click2api_reply_receipt_ids
      where reply_id = v_reply.id;
    if v_alias.queue_id is not null and v_alias.queue_id <> v_queue_id then
      return v_unmatched;
    end if;
    if v_message_id <> v_queue_id::text then
      if (v_alias.wamid is not null and v_alias.wamid <> v_message_id)
        or (v_reply.provider_message_id like 'wamid.%'
            and v_reply.provider_message_id <> v_message_id)
        or exists (select 1 from public.whatsapp_operator_reply_outbox r
          where r.id <> v_reply.id and r.provider_message_id = v_message_id)
        or exists (select 1 from public.whatsapp_click2api_reply_receipt_ids a
          where a.reply_id <> v_reply.id and a.wamid = v_message_id) then
        return v_unmatched;
      end if;
      if v_alias.wamid is null then
        -- Only fresh verified bridges may bind previously accepted replies.
        -- Historical terminal failures/quarantines never acquire aliases.
        if v_reply.status not in ('ACCEPTED', 'DELIVERED', 'READ')
          or v_reply.accepted_at is null
          or not exists (select 1 from public.whatsapp_operator_reply_events e
            where e.reply_id = v_reply.id and e.event_type = 'PROVIDER_ACCEPTED'
              and e.evidence->>'provider' = 'click2api'
              and jsonb_typeof(e.evidence->'provider_http_status') = 'number'
              and e.evidence->>'provider_http_status' ~ '^2[0-9]{2}
          return v_unmatched;
        end if;
        insert into public.whatsapp_click2api_reply_receipt_ids(reply_id, queue_id, wamid)
        values (v_reply.id, v_queue_id, v_message_id)
        on conflict (reply_id) do update set wamid = excluded.wamid
          where whatsapp_click2api_reply_receipt_ids.queue_id = excluded.queue_id
            and whatsapp_click2api_reply_receipt_ids.wamid is null;
      end if;
    end if;
  end if;
  return public.persist_whatsapp_operator_reply_provider_status(
    v_reply.provider_message_id, p_status, p_evidence
  );
end;
$$;
revoke all on function public.persist_whatsapp_operator_reply_correlated_status(text, text, jsonb, text) from public, anon, authenticated;
grant execute on function public.persist_whatsapp_operator_reply_correlated_status(text, text, jsonb, text) to service_role;

              and e.evidence->>'provider_message_id' = v_reply.provider_message_id) then
          return v_unmatched;
        end if;
        insert into public.whatsapp_click2api_reply_receipt_ids(reply_id, queue_id, wamid)
        values (v_reply.id, v_queue_id, v_message_id)
        on conflict (reply_id) do update set wamid = excluded.wamid
          where whatsapp_click2api_reply_receipt_ids.queue_id = excluded.queue_id
            and whatsapp_click2api_reply_receipt_ids.wamid is null;
      end if;
    end if;
  end if;
  return public.persist_whatsapp_operator_reply_provider_status(
    v_reply.provider_message_id, p_status, p_evidence
  );
end;
$$;
revoke all on function public.persist_whatsapp_operator_reply_correlated_status(text, text, jsonb, text) from public, anon, authenticated;
grant execute on function public.persist_whatsapp_operator_reply_correlated_status(text, text, jsonb, text) to service_role;
