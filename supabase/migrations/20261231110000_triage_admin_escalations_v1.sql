-- Send escalated records to an admin owner.
--
-- Adds an ADMIN box to the triage team owners. While it has an active staff owner, a record that is escalated goes to
-- that person instead of the named or department owner, and returns to them when the escalation is cleared. Escalated
-- means: a WhatsApp case marked ESCALATED, a support ticket escalated to the head of department, or a critical sales
-- escalation. A late or panic order and an S1 dispatch exception are urgent, not escalated, and stay with their owner.
-- With no ADMIN owner set, nothing changes.
--
-- Central must accept the ADMIN row before this is applied: its current reader refuses a sixth team.

begin;

alter table public.ops_triage_team_owners drop constraint ops_triage_team_owners_team_check;
alter table public.ops_triage_team_owners add constraint ops_triage_team_owners_team_check
  check (team in ('SALES', 'CUSTOMER_SERVICE', 'LOGISTICS', 'OPERATIONS', 'FINANCE', 'ADMIN'));

create function public.ops_triage_escalated_keys_v1()
returns table (source_key text)
language sql
stable
security definer
set search_path = ''
as $$
  select 'wa_case:' || c.id from public.whatsapp_communication_cases c where c.accountability_status = 'ESCALATED'
  union all
  select 'support_ticket:' || t.id from public.support_tickets t where t.escalated_to_hod
  union all
  select 'sales_escalation:' || s.id from public.sales_escalations s where s.severity = 'critical'
$$;
revoke all on function public.ops_triage_escalated_keys_v1() from public, anon, authenticated, service_role;

create or replace function public.set_ops_triage_team_owner_v1(p_team text, p_owner_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_ops_triage_admin_v1() then
    raise exception 'TRIAGE_FORBIDDEN' using errcode = '42501';
  end if;
  if p_team is null or p_team not in ('SALES', 'CUSTOMER_SERVICE', 'LOGISTICS', 'OPERATIONS', 'FINANCE', 'ADMIN') then
    raise exception 'TRIAGE_TEAM_INVALID' using errcode = '22023';
  end if;
  if not coalesce(public.is_internal_staff(p_owner_id), false) then
    raise exception 'TRIAGE_OWNER_INVALID' using errcode = '22023';
  end if;
  insert into public.ops_triage_team_owners as o (team, owner_id, set_by)
  values (p_team, p_owner_id, auth.uid())
  on conflict (team) do update
    set owner_id = excluded.owner_id, set_by = excluded.set_by, set_at = statement_timestamp();
end;
$$;

create or replace function public.list_ops_triage_team_owners_v1()
returns table (team text, owner_id uuid, owner_name text, set_at timestamptz)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_ops_triage_admin_v1() then
    raise exception 'TRIAGE_FORBIDDEN' using errcode = '42501';
  end if;
  return query
    select t.team, o.owner_id, u.full_name, o.set_at
    from unnest(array['SALES', 'CUSTOMER_SERVICE', 'LOGISTICS', 'OPERATIONS', 'FINANCE', 'ADMIN']) as t(team)
    left join public.ops_triage_team_owners o on o.team = t.team
    left join public.users u on u.id = o.owner_id
    order by t.team;
end;
$$;

create or replace function public.sync_ops_triage_items_v1(
  p_lookback_days integer default 30,
  p_now timestamptz default statement_timestamp()
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_result jsonb;
begin
  if p_lookback_days is null or p_lookback_days not between 1 and 365 or p_now is null then
    raise exception 'TRIAGE_SYNC_INPUT_INVALID' using errcode = '22023';
  end if;
  -- One run at a time: two refreshes must not race.
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('ops_triage_sync_v1', 0));

  with candidate as materialized (
    select c.source_key, c.team, c.hard_stop,
      c.late_since < p_now - make_interval(days => p_lookback_days) as is_older,
      case
        -- An escalation goes up to the admin owner, past whoever the record names.
        when e.source_key is not null and public.is_internal_staff(a.owner_id) then a.owner_id
        when public.is_internal_staff(c.named_owner_id) then c.named_owner_id
        when public.is_internal_staff(o.owner_id) then o.owner_id
      end as owner_id
    from public.ops_triage_candidates_v1(p_now) c
    left join public.ops_triage_team_owners o on o.team = c.team
    left join public.ops_triage_team_owners a on a.team = 'ADMIN'
    left join public.ops_triage_escalated_keys_v1() e on e.source_key = c.source_key
  ), judged as materialized (
    select c.*, i.id as item_id, i.resolved_at, coalesce(i.resolved_at is null and i.id is not null, false) as is_open
    from candidate c
    left join public.ops_triage_items i on i.source_key = c.source_key
  ), opened as (
    insert into public.ops_triage_items (source_key, owner_id, hard_stop)
    select j.source_key, j.owner_id, j.hard_stop from judged j
    where j.item_id is null and j.owner_id is not null and not j.is_older
    returning 1
  ), reopened as (
    update public.ops_triage_items i
    set resolved_at = null, owner_id = j.owner_id, hard_stop = j.hard_stop
    from judged j
    where i.id = j.item_id and not j.is_open and j.owner_id is not null and not j.is_older
    returning 1
  ), updated as (
    -- An open item whose owner has left and has no replacement keeps its last owner until one is set.
    update public.ops_triage_items i
    set owner_id = coalesce(j.owner_id, i.owner_id), hard_stop = j.hard_stop
    from judged j
    where i.id = j.item_id and j.is_open
      and (i.owner_id is distinct from coalesce(j.owner_id, i.owner_id) or i.hard_stop is distinct from j.hard_stop)
    returning 1
  ), resolved as (
    update public.ops_triage_items i
    set resolved_at = p_now
    where i.resolved_at is null
      and split_part(i.source_key, ':', 1) in ('wa_case', 'order', 'support_ticket', 'dispatch_exception',
        'wa_reconciliation', 'sales_escalation', 'production_issue')
      and not exists (select 1 from candidate c where c.source_key = i.source_key)
    returning 1
  )
  select jsonb_build_object(
    'opened', (select count(*) from opened),
    'reopened', (select count(*) from reopened),
    'updated', (select count(*) from updated),
    'resolved', (select count(*) from resolved),
    'older_not_opened', (select count(*) from judged j where j.is_older and not j.is_open),
    'unowned', coalesce((
      select jsonb_object_agg(u.team, u.n)
      from (select j.team, count(*) as n from judged j where j.owner_id is null and not j.is_older group by j.team) u
    ), '{}'::jsonb)
  ) into v_result;
  return v_result;
end;
$$;

commit;
