-- Let staff ask for help on a message that nobody owns yet.
--
-- A help request marks the case ESCALATED, and an escalated case must have an owner. Most cases have none, so the
-- request failed with a database error. The person asked for help now becomes the owner, or the person asking when
-- nobody was named. An owner who is already there is kept.

begin;

create or replace function public.whatsapp_escalate_case(p_case_id uuid, p_escalation_level integer, p_reason text, p_escalated_to_team text, p_due_at timestamp with time zone, p_department_task_id uuid DEFAULT NULL::uuid, p_escalated_to_user_id uuid DEFAULT NULL::uuid, p_idempotency_key text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
declare
  v_actor uuid:=auth.uid();
  v_case public.whatsapp_communication_cases%rowtype;
  v_escalation public.whatsapp_case_escalations%rowtype;
  v_team text:=upper(btrim(coalesce(p_escalated_to_team,'')));
  v_reason text:=btrim(coalesce(p_reason,''));
  v_key text:=btrim(coalesce(p_idempotency_key,''));
begin
  if v_actor is null or not public.has_whatsapp_permission('wa.intake.assign') then raise exception 'WhatsApp assignment permission required' using errcode='42501'; end if;
  if p_escalation_level not between 1 and 5 then raise exception 'escalation level must be 1-5'; end if;
  if length(v_reason)<5 or length(v_reason)>1000 then raise exception 'escalation reason required'; end if;
  if not public.whatsapp_b2b_response_team_allowed(v_team) then raise exception 'unsupported escalation team'; end if;
  if p_due_at is null or p_due_at<=statement_timestamp() then raise exception 'future escalation due time required'; end if;
  if v_key='' or length(v_key)>160 then raise exception 'idempotency key required'; end if;

  select * into v_case from public.whatsapp_communication_cases where id=p_case_id for update;
  if not found then raise exception 'WhatsApp communication case not found'; end if;
  if v_case.status in ('CLOSED','CANCELLED') then raise exception 'closed case cannot be escalated'; end if;
  if p_department_task_id is not null and not exists(select 1 from public.whatsapp_case_department_tasks t where t.id=p_department_task_id and t.case_id=p_case_id) then
    raise exception 'department task belongs to another case';
  end if;

  select * into v_escalation from public.whatsapp_case_escalations where case_id=p_case_id and correlation_key='case-escalate:'||v_key;
  if found then return jsonb_build_object('case_id',p_case_id,'escalation_id',v_escalation.id,'idempotent_replay',true); end if;

  insert into public.whatsapp_case_escalations(case_id,department_task_id,escalation_level,reason,escalated_to_team,escalated_to_user_id,due_at,correlation_key)
  values(p_case_id,p_department_task_id,p_escalation_level,v_reason,v_team,p_escalated_to_user_id,p_due_at,'case-escalate:'||v_key)
  returning * into v_escalation;

  update public.whatsapp_communication_cases
  set accountability_status='ESCALATED',last_escalated_at=statement_timestamp(),
      accountable_team=coalesce(accountable_team,v_team),
      accountable_owner_id=coalesce(accountable_owner_id,p_escalated_to_user_id,v_actor),
      assigned_at=coalesce(assigned_at,statement_timestamp()),
      assigned_by=coalesce(assigned_by,v_actor),
      next_action='Escalated: '||v_reason,next_action_due_at=p_due_at,updated_at=statement_timestamp()
  where id=p_case_id;

  insert into public.whatsapp_case_events(case_id,event_type,actor_id,actor_type,correlation_key,resulting_state,metadata)
  values(p_case_id,'CASE_ESCALATED',v_actor,'OPERATOR','case-escalate:'||v_key,
    jsonb_build_object('level',p_escalation_level,'team',v_team,'due_at',p_due_at),
    jsonb_build_object('escalation_id',v_escalation.id,'reason',v_reason,'department_task_id',p_department_task_id));

  return jsonb_build_object('case_id',p_case_id,'escalation_id',v_escalation.id,'idempotent_replay',false);
end;
$function$;

revoke all on function public.whatsapp_escalate_case(uuid, integer, text, text, timestamp with time zone, uuid, uuid, text) from public, anon;
grant execute on function public.whatsapp_escalate_case(uuid, integer, text, text, timestamp with time zone, uuid, uuid, text) to authenticated, service_role;

commit;
