-- Durable retry record for packet commercial-evidence sync (PR #749).
-- The trigger writes it inside the stitching transaction, so a crash cannot lose the work.
create table public.whatsapp_packet_commercial_sync (
  packet_id uuid primary key references public.whatsapp_message_packets(id) on delete cascade,
  version bigint not null default 1,
  synced_version bigint not null default 0,
  pending boolean generated always as (version > synced_version) stored,
  attempts integer not null default 0,
  last_error text,
  updated_at timestamptz not null default now()
);

create index whatsapp_packet_commercial_sync_pending_idx
  on public.whatsapp_packet_commercial_sync (updated_at) where pending;

alter table public.whatsapp_packet_commercial_sync enable row level security;
revoke all on table public.whatsapp_packet_commercial_sync from public, anon, authenticated, service_role;
grant select, update on table public.whatsapp_packet_commercial_sync to service_role;

create function public.mark_whatsapp_packet_commercial_sync_pending()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.whatsapp_packet_commercial_sync as s (packet_id)
  values (new.packet_id)
  on conflict (packet_id) do update
    set version = s.version + 1, updated_at = now();
  return new;
end;
$$;

revoke all on function public.mark_whatsapp_packet_commercial_sync_pending() from public, anon, authenticated;

create trigger whatsapp_messages_mark_commercial_sync
  after insert or update of packet_id on public.whatsapp_messages
  for each row
  when (new.packet_id is not null and new.direction = 'inbound')
  execute function public.mark_whatsapp_packet_commercial_sync_pending();
