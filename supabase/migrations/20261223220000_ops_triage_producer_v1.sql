-- Fill the operations triage queue.
--
-- ops_triage_items, its snoozes and Central's queue have been live since 20261209150000, but nothing ever wrote an
-- item, so the queue was always empty. This adds the producer.
--
-- An item opens when a record is late or escalated and somebody owns it. The owner is the person named on the record;
-- if there is none, the person an admin has named for that team. A record with no owner either way is counted in the
-- result under its team, never assigned to a guess.
--
-- source_key is '<kind>:<record id>', with kind one of wa_case, order, support_ticket, dispatch_exception,
-- wa_reconciliation, sales_escalation, production_issue. Central uses the kind for its label and link.
--
-- hard_stop (cannot be snoozed) is set only from a state the record already carries: an escalated case or ticket, a
-- panic order, an S1 dispatch exception, a critical sales escalation.
--
-- Applying this migration opens no item: no team owner is set, and the scheduled run is created switched off.

begin;

create table public.ops_triage_team_owners (
  team text primary key check (team in ('SALES', 'CUSTOMER_SERVICE', 'LOGISTICS', 'OPERATIONS', 'FINANCE')),
  owner_id uuid not null references public.users(id) on delete restrict,
  set_by uuid not null references public.users(id) on delete restrict,
  set_at timestamptz not null default statement_timestamp()
);
alter table public.ops_triage_team_owners enable row level security;
revoke all on public.ops_triage_team_owners from public, anon, authenticated, service_role;
comment on table public.ops_triage_team_owners is
  'Who receives a team''s triage items when the record itself names nobody. Written only by set_ops_triage_team_owner_v1.';

create function public.is_ops_triage_admin_v1()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(public.is_internal_staff(auth.uid()), false)
    and coalesce(upper(public.get_user_role(auth.uid())), '') in ('ADMIN', 'SUPER_ADMIN');
$$;
revoke all on function public.is_ops_triage_admin_v1() from public, anon, authenticated, service_role;

create function public.set_ops_triage_team_owner_v1(p_team text, p_owner_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_ops_triage_admin_v1() then
    raise exception 'TRIAGE_FORBIDDEN' using errcode = '42501';
  end if;
  if p_team is null or p_team not in ('SALES', 'CUSTOMER_SERVICE', 'LOGISTICS', 'OPERATIONS', 'FINANCE') then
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

create function public.list_ops_triage_team_owners_v1()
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
    from unnest(array['SALES', 'CUSTOMER_SERVICE', 'LOGISTICS', 'OPERATIONS', 'FINANCE']) as t(team)
    left join public.ops_triage_team_owners o on o.team = t.team
    left join public.users u on u.id = o.owner_id
    order by t.team;
end;
$$;

-- Every record that needs attention now, with the owner it names and the team it falls to.
create function public.ops_triage_candidates_v1(p_now timestamptz)
returns table (source_key text, named_owner_id uuid, team text, hard_stop boolean, late_since timestamptz)
language sql
stable
security definer
set search_path = ''
as $$
  select 'wa_case:' || c.id, c.accountable_owner_id, upper(coalesce(nullif(btrim(c.accountable_team), ''), 'OPERATIONS')),
    c.accountability_status = 'ESCALATED', coalesce(c.next_action_due_at, c.last_escalated_at, c.created_at)
  from public.whatsapp_communication_cases c
  where c.status in ('OPEN', 'NEEDS_IDENTITY', 'NEEDS_CLARIFICATION', 'READY_FOR_DRAFT')
    and (c.next_action_due_at < p_now or c.accountability_status = 'ESCALATED')

  union all
  -- A promised day has passed once the next day starts in India.
  select 'order:' || o.id, co.account_manager_id, 'OPERATIONS', o.is_panic,
    case when o.is_late then (o.due_date + 1)::timestamp at time zone 'Asia/Kolkata' else o.created_at end
  from (
    select r.id, r.company_id, r.created_at, r.due_date,
      coalesce(r.due_date < (p_now at time zone 'Asia/Kolkata')::date, false) as is_late,
      lower(btrim(coalesce(r.dispatch_urgency, ''))) = 'panic' as is_panic
    from (
      select x.id, x.company_id, x.created_at, x.dispatch_urgency,
        coalesce(x.admin_promised_date, x.estimated_despatch_date, x.system_estimated_date, x.requested_dispatch_date) as due_date
      from public.orders x
      where x.status not in ('draft', 'cart', 'cancelled', 'closed', 'dispatched', 'delivered')
        and not x.is_duplicate
    ) r
  ) o
  left join public.companies co on co.id = o.company_id
  where o.is_late or o.is_panic

  union all
  select 'support_ticket:' || t.id, t.assigned_employee_id, 'CUSTOMER_SERVICE', coalesce(t.escalated_to_hod, false),
    coalesce(t.sla_resolution_due, t.created_at)
  from public.support_tickets t
  where lower(coalesce(t.status, 'open')) not in ('resolved', 'closed', 'rejected', 'cancelled')
    and (t.sla_resolution_due < p_now or coalesce(t.escalated_to_hod, false))

  union all
  select 'dispatch_exception:' || e.id, e.owner_id, 'LOGISTICS', e.severity = 'S1', coalesce(e.resolution_due_at, e.detected_at)
  from public.b2b_dispatch_exceptions e
  where e.status not in ('resolved', 'voided') and (e.resolution_due_at < p_now or e.severity = 'S1')

  union all
  select 'wa_reconciliation:' || r.id, r.owner_id, upper(coalesce(nullif(btrim(r.owner_team), ''), 'OPERATIONS')), false, r.due_at
  from public.whatsapp_reconciliation_exceptions r
  where r.resolved_at is null and r.due_at < p_now

  union all
  select 'sales_escalation:' || s.id, coalesce(s.assigned_to, s.sales_exec_id), 'SALES', s.severity = 'critical', s.created_at
  from public.sales_escalations s
  where s.status in ('open', 'acknowledged')

  union all
  select 'production_issue:' || i.id, j.assigned_to, 'OPERATIONS', false, i.created_at
  from public.production_issues i
  left join public.production_jobs j on j.id = i.job_id
  where i.status = 'open'
$$;
revoke all on function public.ops_triage_candidates_v1(timestamptz) from public, anon, authenticated, service_role;

-- Bring ops_triage_items in line with the records above. Records late for longer than p_lookback_days are counted, not
-- opened, so an old backlog does not bury today's work; an item that is already open stays open until its record is done.
create function public.sync_ops_triage_items_v1(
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
  -- One run at a time: the scheduled run and an admin refresh must not race.
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('ops_triage_sync_v1', 0));

  with candidate as materialized (
    select c.source_key, c.team, c.hard_stop,
      c.late_since < p_now - make_interval(days => p_lookback_days) as is_older,
      case
        when public.is_internal_staff(c.named_owner_id) then c.named_owner_id
        when public.is_internal_staff(o.owner_id) then o.owner_id
      end as owner_id
    from public.ops_triage_candidates_v1(p_now) c
    left join public.ops_triage_team_owners o on o.team = c.team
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

create function public.refresh_ops_triage_items_v1()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_ops_triage_admin_v1() then
    raise exception 'TRIAGE_FORBIDDEN' using errcode = '42501';
  end if;
  return public.sync_ops_triage_items_v1();
end;
$$;

revoke all on function public.set_ops_triage_team_owner_v1(text, uuid) from public, anon, authenticated, service_role;
revoke all on function public.list_ops_triage_team_owners_v1() from public, anon, authenticated, service_role;
revoke all on function public.sync_ops_triage_items_v1(integer, timestamptz) from public, anon, authenticated, service_role;
revoke all on function public.refresh_ops_triage_items_v1() from public, anon, authenticated, service_role;
grant execute on function public.set_ops_triage_team_owner_v1(text, uuid) to authenticated;
grant execute on function public.list_ops_triage_team_owners_v1() to authenticated;
grant execute on function public.refresh_ops_triage_items_v1() to authenticated;
grant execute on function public.sync_ops_triage_items_v1(integer, timestamptz) to service_role;

comment on function public.sync_ops_triage_items_v1(integer, timestamptz) is
  'Opens, updates and resolves ops_triage_items from late or escalated records. Returns counts, including unowned records per team.';

do $$
declare
  v_jobid bigint;
begin
  if not exists (select 1 from cron.job j where j.jobname = 'ops-triage-sync-ten-minutes') then
    v_jobid := cron.schedule('ops-triage-sync-ten-minutes', '*/10 * * * *', 'select public.sync_ops_triage_items_v1();');
    perform cron.alter_job(v_jobid, active := false);
  end if;
end
$$;

commit;
