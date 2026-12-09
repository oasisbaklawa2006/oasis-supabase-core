create table if not exists public.ops_triage_items (
  id uuid primary key default gen_random_uuid(),
  source_key text not null unique,
  owner_id uuid not null,
  hard_stop boolean not null,
  resolved_at timestamptz
);
create table if not exists public.ops_triage_snoozes (
  item_id uuid not null references public.ops_triage_items(id),
  actor_id uuid not null,
  snoozed_at timestamptz not null,
  snoozed_until timestamptz not null,
  primary key (item_id, actor_id),
  check (snoozed_until > snoozed_at and snoozed_until <= snoozed_at + interval '24 hours')
);
alter table public.ops_triage_items enable row level security;
alter table public.ops_triage_snoozes enable row level security;
revoke all on public.ops_triage_items, public.ops_triage_snoozes from public, anon, authenticated, service_role;
grant select, insert, update on public.ops_triage_items to service_role;

create or replace function public.snooze_ops_triage_item_v1(p_item_id uuid, p_until timestamptz)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_actor uuid := auth.uid();
  v_now timestamptz := clock_timestamp();
  v_item public.ops_triage_items;
begin
  if v_actor is null or not coalesce(public.is_internal_staff(v_actor), false) then
    raise exception 'TRIAGE_FORBIDDEN' using errcode = '42501';
  end if;
  select * into v_item from public.ops_triage_items i where i.id = p_item_id for update;
  if not found or v_item.owner_id <> v_actor or v_item.hard_stop or v_item.resolved_at is not null then
    raise exception 'TRIAGE_FORBIDDEN' using errcode = '42501';
  end if;
  if p_until is null or p_until <= v_now or p_until > v_now + interval '24 hours' then
    raise exception 'SNOOZE_WINDOW_INVALID' using errcode = '22023';
  end if;
  insert into public.ops_triage_snoozes (item_id, actor_id, snoozed_at, snoozed_until)
    values (p_item_id,v_actor,v_now,p_until)
    on conflict (item_id, actor_id) do update set snoozed_at = excluded.snoozed_at, snoozed_until = excluded.snoozed_until;
end;
$$;

create or replace function public.recall_ops_triage_item_v1(p_item_id uuid, p_actor_id uuid default null)
returns void language plpgsql security definer set search_path = '' as $$
declare v_actor uuid := auth.uid();
begin
  if v_actor is null or (coalesce(p_actor_id,v_actor) <> v_actor
    and (coalesce(public.get_user_role(v_actor), '') not in ('ADMIN','SUPER_ADMIN','CMD')
      or not exists (select 1 from public.users u where u.id = v_actor and u.is_active))) then
    raise exception 'TRIAGE_FORBIDDEN' using errcode = '42501';
  end if;
  perform 1 from public.ops_triage_items i where i.id = p_item_id for update;
  delete from public.ops_triage_snoozes s where s.item_id = p_item_id and s.actor_id = coalesce(p_actor_id,v_actor);
end;
$$;

create or replace function public.list_my_ops_triage_snoozes_v1()
returns table(item_id uuid, snoozed_until timestamptz)
language sql stable security definer set search_path = '' as $$
  select s.item_id,s.snoozed_until from public.ops_triage_snoozes s
  join public.ops_triage_items i on i.id = s.item_id
  where s.actor_id = auth.uid() and i.owner_id = auth.uid()
    and public.is_internal_staff(auth.uid()) and not i.hard_stop
    and i.resolved_at is null and s.snoozed_until > statement_timestamp()
$$;
revoke all on function public.snooze_ops_triage_item_v1(uuid,timestamptz),
  public.recall_ops_triage_item_v1(uuid,uuid), public.list_my_ops_triage_snoozes_v1() from public, anon, authenticated;
grant execute on function public.snooze_ops_triage_item_v1(uuid,timestamptz),
  public.recall_ops_triage_item_v1(uuid,uuid), public.list_my_ops_triage_snoozes_v1() to authenticated;

create or replace function public.invalidate_ops_triage_snoozes_v1()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  delete from public.ops_triage_snoozes s where s.item_id = new.id;
  return new;
end;
$$;
revoke all on function public.invalidate_ops_triage_snoozes_v1() from public, anon, authenticated;
drop trigger if exists invalidate_ops_triage_snoozes on public.ops_triage_items;
create trigger invalidate_ops_triage_snoozes
after update of owner_id, hard_stop, resolved_at on public.ops_triage_items
for each row when (old.owner_id is distinct from new.owner_id or old.hard_stop is distinct from new.hard_stop
  or old.resolved_at is distinct from new.resolved_at)
execute function public.invalidate_ops_triage_snoozes_v1();
