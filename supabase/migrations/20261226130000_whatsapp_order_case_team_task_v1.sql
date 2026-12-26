-- Put WhatsApp orders, and messages nobody could read automatically, on a team's task list.
--
-- Central's WhatsApp queue lists department tasks. Enquiries, complaints and payment messages got one; an ORDER case
-- never did, whatever its outcome, and neither did the fallback case for a message the automation could not read. Both
-- could only be found by scrolling "All Conversations". Every order that is still waiting for a person now has one open
-- Sales task due in 4 hours, and every fallback case one Operations task due in 1 hour, the due time it already had.
--
-- A message that skips the order evaluation (an enquiry, a delivery question, or an order whose quantities need a
-- person) also kept no customer, even when the sender's number was recognised. It is now attached the same way the
-- order evaluation does it: as a suggestion that staff can still confirm or change.
--
-- No message is sent, no order or draft is created, and the rules that decide what may be automated are unchanged.

begin;

create or replace function public.whatsapp_attach_recognised_customer_v1(p_case_id uuid, p_contact_id uuid)
returns boolean
language plpgsql
security definer
set search_path to 'pg_catalog', 'public'
as $function$
declare
  v_customer record;
begin
  perform 1 from public.whatsapp_communication_cases c
  where c.id = p_case_id and c.company_id is null and c.status not in ('CLOSED', 'CANCELLED')
    and not exists (
      select 1 from public.whatsapp_case_identities i
      where i.case_id = c.id and i.identity_role = 'COMMERCIAL_CUSTOMER'
    )
  for update of c;
  if not found then return false; end if;

  -- The sender's own number or standing authorisation only. Nothing the message claims is used here.
  select * into v_customer from public.whatsapp_resolve_governed_customer(p_contact_id, '{}'::jsonb);
  if v_customer.resolution_status is distinct from 'RESOLVED' then return false; end if;

  insert into public.whatsapp_case_identities(
    case_id, identity_role, party_type, party_id, display_label, phone_e164, resolution_status, confidence, evidence
  )
  select p_case_id, 'COMMERCIAL_CUSTOMER', 'COMPANY', v_customer.company_id, v_customer.business_name,
    k.phone_number, 'SUGGESTED', 1.0,
    jsonb_build_array(jsonb_build_object('source', 'SENDER_NUMBER', 'method', v_customer.match_method))
  from public.whatsapp_contacts k where k.id = p_contact_id
  on conflict (case_id, identity_role) do nothing;

  update public.whatsapp_communication_cases
  set company_id = v_customer.company_id,
      status = case when status = 'NEEDS_IDENTITY' then 'OPEN' else status end,
      updated_at = statement_timestamp()
  where id = p_case_id;
  return true;
end;
$function$;

create or replace function public.whatsapp_ensure_order_case_task_v1(p_case_id uuid)
returns boolean
language plpgsql
security definer
set search_path to 'pg_catalog', 'public'
as $function$
declare
  v_case public.whatsapp_communication_cases%rowtype;
  v_due timestamptz := statement_timestamp() + interval '4 hours';
begin
  select * into v_case from public.whatsapp_communication_cases where id = p_case_id for update;
  if not found or v_case.case_type <> 'ORDER' or v_case.sales_order_draft_id is not null
     or v_case.status in ('CLOSED', 'CANCELLED') then
    return false;
  end if;
  -- One live task per order, whichever team holds it.
  if exists (
    select 1 from public.whatsapp_case_department_tasks t
    where t.case_id = p_case_id and t.status in ('OPEN', 'IN_PROGRESS', 'BLOCKED')
  ) then
    return false;
  end if;

  insert into public.whatsapp_case_department_tasks(
    case_id, department, task_type, instructions, status, due_at, correlation_key, created_by
  )
  -- A completed task followed by a new message from the customer opens the next one.
  select p_case_id, coalesce(nullif(btrim(v_case.accountable_team), ''), 'SALES'), 'ACCOUNTABLE_RESPONSE_OWNER',
    'The customer sent an order. Check the items and quantities, then place it or reply.',
    'OPEN', v_due, 'order-case-task:' || count(*)::text, public.whatsapp_core_c_ensure_system_principal()
  from public.whatsapp_case_department_tasks t where t.case_id = p_case_id
  on conflict (case_id, correlation_key) do nothing;
  if not found then return false; end if;

  update public.whatsapp_communication_cases
  set accountable_team = coalesce(nullif(btrim(accountable_team), ''), 'SALES'),
      next_action_due_at = coalesce(next_action_due_at, v_due),
      updated_at = statement_timestamp()
  where id = p_case_id;
  return true;
end;
$function$;

revoke all on function public.whatsapp_attach_recognised_customer_v1(uuid, uuid) from public, anon, authenticated;
revoke all on function public.whatsapp_ensure_order_case_task_v1(uuid) from public, anon, authenticated;
grant execute on function public.whatsapp_attach_recognised_customer_v1(uuid, uuid) to service_role;
grant execute on function public.whatsapp_ensure_order_case_task_v1(uuid) to service_role;

CREATE OR REPLACE FUNCTION public.whatsapp_materialize_packet_ai_case(p_packet_id uuid, p_interpretation_id uuid, p_job_id uuid DEFAULT NULL::uuid, p_lease_token uuid DEFAULT NULL::uuid, p_packet_revision bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
declare
  v_role text := coalesce(auth.jwt() ->> 'role', '');
  v_packet public.whatsapp_message_packets%rowtype;
  v_contact public.whatsapp_contacts%rowtype;
  v_ai public.whatsapp_packet_ai_interpretations%rowtype;
  v_conclusion jsonb;
  v_intent text;
  v_case_type text;
  v_case public.whatsapp_communication_cases%rowtype;
  v_recommended_action text;
  v_primary_department text;
  v_contributors jsonb;
  v_reply_clearance text;
  v_draft_reply text;
  v_ambiguity_count integer := 0;
  v_event_key text;
  v_correction_guard jsonb;
  v_d4 jsonb := '{"ambiguous": false}'::jsonb;
  v_has_corrections boolean := false;
  v_clarification jsonb;
  v_non_order jsonb;
  v_autonomy_outcome text := null;
  v_human_decision_required boolean := true;
  v_autonomy jsonb := '{}'::jsonb;
  v_draft_execution jsonb;
  v_potential_order_ambiguity boolean := false;
begin
  if v_role <> 'service_role' then
    raise exception 'trusted packet processor required' using errcode = '42501';
  end if;

  if p_job_id is not null then
    perform public.whatsapp_require_packet_ai_dispatch_lease(
      p_job_id, p_lease_token, p_packet_revision
    );
  end if;

  select * into v_packet from public.whatsapp_message_packets where id = p_packet_id;
  if not found then raise exception 'WhatsApp packet not found'; end if;

  select * into v_ai from public.whatsapp_packet_ai_interpretations
  where id = p_interpretation_id and packet_id = p_packet_id;
  if not found then raise exception 'packet AI interpretation not found for packet'; end if;

  select * into v_contact from public.whatsapp_contacts where id = v_packet.contact_id;
  if not found then raise exception 'WhatsApp packet contact not found'; end if;

  v_conclusion := case when jsonb_typeof(v_ai.interpretation -> 'conclusion') = 'object'
    then v_ai.interpretation -> 'conclusion' else '{}'::jsonb end;
  v_intent := upper(coalesce(nullif(btrim(v_conclusion ->> 'intent'), ''), 'UNCLEAR'));
  v_case_type := case v_intent
    when 'NEW_ORDER' then 'ORDER' when 'ORDER' then 'ORDER'
    when 'AMENDMENT' then 'ORDER_CHANGE' when 'ORDER_CHANGE' then 'ORDER_CHANGE'
    when 'CANCELLATION' then 'CANCELLATION' when 'ENQUIRY' then 'ENQUIRY'
    when 'COMPLAINT' then 'COMPLAINT' when 'PAYMENT_ADVICE' then 'PAYMENT_ADVICE'
    when 'ACCOUNT_QUERY' then 'ACCOUNT_QUERY' when 'FINANCE' then 'ACCOUNT_QUERY'
    when 'DELIVERY_QUERY' then 'DISPATCH' when 'DISPATCH' then 'DISPATCH'
    when 'SPECIFICATION_QUERY' then 'SPECIFICATION' when 'SPECIFICATION' then 'SPECIFICATION'
    else 'UNCLASSIFIED' end;
  v_recommended_action := nullif(btrim(coalesce(v_conclusion ->> 'recommended_action', '')), '');
  v_primary_department := nullif(upper(btrim(coalesce(v_conclusion ->> 'primary_department', ''))), '');
  v_contributors := case when jsonb_typeof(v_conclusion -> 'contributor_departments') = 'array'
    then v_conclusion -> 'contributor_departments' else '[]'::jsonb end;
  v_reply_clearance := nullif(upper(btrim(coalesce(v_conclusion ->> 'reply_clearance', ''))), '');
  v_draft_reply := nullif(btrim(coalesce(v_conclusion ->> 'draft_reply', '')), '');
  v_ambiguity_count := case when jsonb_typeof(v_conclusion -> 'ambiguities') = 'array'
    then jsonb_array_length(v_conclusion -> 'ambiguities') else 0 end;
  v_has_corrections := jsonb_typeof(v_conclusion -> 'corrections') = 'array'
    and jsonb_array_length(v_conclusion -> 'corrections') > 0;

  insert into public.whatsapp_communication_cases (
    packet_id, case_type, status, next_action, source_channel, rule_version
  ) values (
    p_packet_id, v_case_type, 'NEEDS_IDENTITY', v_recommended_action, 'WHATSAPP', 'packet-ai-b2b-v1'
  )
  on conflict (packet_id) do update
  set case_type = case when public.whatsapp_communication_cases.accountability_status = 'UNASSIGNED'
      and public.whatsapp_communication_cases.status in ('OPEN', 'NEEDS_IDENTITY', 'NEEDS_CLARIFICATION', 'READY_FOR_DRAFT')
      then excluded.case_type else public.whatsapp_communication_cases.case_type end,
      next_action = case when public.whatsapp_communication_cases.accountability_status = 'UNASSIGNED'
      and public.whatsapp_communication_cases.status in ('OPEN', 'NEEDS_IDENTITY', 'NEEDS_CLARIFICATION', 'READY_FOR_DRAFT')
      then excluded.next_action else public.whatsapp_communication_cases.next_action end,
      rule_version = case when public.whatsapp_communication_cases.accountability_status = 'UNASSIGNED'
      and public.whatsapp_communication_cases.status in ('OPEN', 'NEEDS_IDENTITY', 'NEEDS_CLARIFICATION', 'READY_FOR_DRAFT')
      then excluded.rule_version else public.whatsapp_communication_cases.rule_version end,
      updated_at = statement_timestamp()
  returning * into v_case;

  insert into public.whatsapp_case_identities (
    case_id, identity_role, party_type, party_id, display_label, phone_e164, resolution_status, confidence, evidence
  ) values (
    v_case.id, 'SUBMITTING_SENDER', 'CONTACT', v_contact.id,
    coalesce(nullif(v_contact.customer_name, ''), nullif(v_contact.company_name, ''), v_contact.phone_number),
    v_contact.phone_number, 'SUGGESTED', 1.0,
    jsonb_build_array(jsonb_build_object('source', 'WHATSAPP_PACKET', 'packet_id', p_packet_id, 'contact_id', v_contact.id))
  )
  on conflict (case_id, identity_role) do update
  set party_type = excluded.party_type, party_id = excluded.party_id, display_label = excluded.display_label,
      phone_e164 = excluded.phone_e164, confidence = excluded.confidence, evidence = excluded.evidence
  where public.whatsapp_case_identities.resolution_status <> 'CONFIRMED';

  v_event_key := 'packet-ai:' || p_interpretation_id::text;
  insert into public.whatsapp_case_events (case_id, event_type, actor_id, actor_type, correlation_key, resulting_state, metadata)
  values (
    v_case.id, 'AI_CONCLUSION_READY', null, 'SYSTEM', v_event_key,
    jsonb_build_object('case_type', v_case_type, 'case_status', v_case.status),
    jsonb_build_object(
      'packet_id', p_packet_id, 'packet_ai_interpretation_id', p_interpretation_id,
      'content_fingerprint', v_ai.content_fingerprint, 'model_version', v_ai.model_version,
      'intent', v_intent, 'summary', coalesce(v_conclusion ->> 'summary', ''),
      'confidence', v_ai.interpretation -> 'confidence', 'ambiguity_count', v_ambiguity_count,
      'recommended_action', v_recommended_action, 'primary_department', v_primary_department,
      'contributor_departments', v_contributors, 'reply_clearance', v_reply_clearance,
      'draft_reply', v_draft_reply, 'conclusion', v_conclusion
    )
  )
  on conflict (case_id, correlation_key) do nothing;

  v_correction_guard := public.whatsapp_core_c_guard_post_so_correction_v1(
    coalesce(
      public.whatsapp_case_potential_order_id_for_correction_guard_v1(v_case.id),
      (
        select d.potential_order_id
        from public.whatsapp_order_autonomy_decisions d
        where d.case_id = v_case.id
        order by d.evaluated_at desc
        limit 1
      )
    ),
    v_intent,
    v_has_corrections
  );
  if v_intent in ('ORDER', 'NEW_ORDER') then
    v_d4 := public.whatsapp_d4_order_ambiguity_v1(p_packet_id, v_conclusion);
  end if;

  if coalesce((v_d4 ->> 'ambiguous')::boolean, false)
     and not coalesce((v_correction_guard ->> 'blocked')::boolean, false) then
    -- WA450-D4: uncertain quantity/correction intent never reaches the autonomy pipeline.
    insert into public.whatsapp_case_events(
      case_id, event_type, actor_type, correlation_key, metadata
    ) values (
      v_case.id, 'ORDER_CORRECTION_AMBIGUITY_ROUTED', 'SYSTEM',
      'wa450-d4-order-ambiguity:' || p_interpretation_id::text,
      jsonb_build_object('packet_id', p_packet_id, 'interpretation_id', p_interpretation_id,
                         'ambiguity', v_d4)
    )
    on conflict (case_id, correlation_key) do nothing;
  elsif coalesce((v_correction_guard ->> 'blocked')::boolean, false) then
    insert into public.whatsapp_case_events(
      case_id, event_type, actor_type, correlation_key, metadata
    ) values (
      v_case.id, 'POST_SO_CORRECTION_ROUTED', 'SYSTEM',
      'core-c-post-so-correction:' || p_interpretation_id::text,
      v_correction_guard
    )
    on conflict (case_id, correlation_key) do nothing;
  elsif v_intent in ('ENQUIRY', 'SPECIFICATION_QUERY', 'SPECIFICATION', 'DELIVERY_QUERY', 'DISPATCH') then
    -- WA-RECOVERY-02: explicit non-order intents never enter the order autonomy evaluator, so they no
    -- longer mint intent_is_not_commercial_order / CLARIFICATION_REQUIRED decisions. Case governance
    -- (receipt, department routing) below is unchanged and remains the only automatic path.
    insert into public.whatsapp_case_events(
      case_id, event_type, actor_type, correlation_key, metadata
    ) values (
      v_case.id, 'NON_ORDER_AUTONOMY_EVALUATION_SKIPPED', 'SYSTEM',
      'wa-recovery-02-non-order-skip:' || p_interpretation_id::text,
      jsonb_build_object('packet_id', p_packet_id, 'interpretation_id', p_interpretation_id, 'intent', v_intent)
    )
    on conflict (case_id, correlation_key) do nothing;
  else
    begin
      v_autonomy := public.whatsapp_evaluate_and_materialize_order_autonomy(
        p_packet_id, p_interpretation_id, p_job_id, p_lease_token, p_packet_revision
      );
    exception when raise_exception then
      -- WA-RECOVERY-02: an order-intent packet whose messages resolve to several potential orders must
      -- not fail the dispatch job into the dead letter. Reaching this point means no candidate has a
      -- sales order (the strict correction guard above would already have raised). No potential order is
      -- selected automatically; the typed ORDER case is routed to governed human review instead.
      if sqlerrm is distinct from 'multiple potential orders are linked to this communication case'
         or v_intent not in ('ORDER', 'NEW_ORDER') then
        raise;
      end if;
      v_potential_order_ambiguity := true;
      v_autonomy := '{}'::jsonb;
      insert into public.whatsapp_case_events(
        case_id, event_type, actor_type, correlation_key, metadata
      ) values (
        v_case.id, 'ORDER_POTENTIAL_ORDER_AMBIGUITY_ROUTED', 'SYSTEM',
        'wa-recovery-02-potential-order-ambiguity:' || p_interpretation_id::text,
        jsonb_build_object('packet_id', p_packet_id, 'interpretation_id', p_interpretation_id, 'intent', v_intent)
      )
      on conflict (case_id, correlation_key) do nothing;
    end;

    v_autonomy_outcome := v_autonomy->>'autonomy_outcome';
    v_human_decision_required := coalesce(
      (v_autonomy->>'human_decision_required')::boolean,
      (v_autonomy_outcome <> 'AUTO_ELIGIBLE'),
      true
    );

    v_draft_execution := null;
    if v_autonomy_outcome = 'AUTO_ELIGIBLE' and v_autonomy->>'decision_id' is not null then
      v_draft_execution := public.whatsapp_execute_autonomous_order_draft_v1(
        (v_autonomy->>'decision_id')::uuid,
        true
      );
    elsif v_autonomy_outcome = 'CLARIFICATION_REQUIRED' and v_autonomy->>'decision_id' is not null then
      v_clarification := public.whatsapp_enqueue_autonomy_clarification_v1(
        (v_autonomy->>'decision_id')::uuid,
        v_draft_reply
      );
    end if;
  end if;

  if v_intent not in ('ORDER', 'NEW_ORDER') or v_case.case_type <> 'ORDER' then
    v_non_order := public.whatsapp_apply_non_order_case_governance_v1(
      v_case.id, p_interpretation_id, v_intent, v_primary_department,
      v_reply_clearance, v_draft_reply
    );
  end if;

  -- The branches above that never evaluate the customer still know who sent the message.
  perform public.whatsapp_attach_recognised_customer_v1(v_case.id, v_contact.id);
  perform public.whatsapp_ensure_order_case_task_v1(v_case.id);

  select * into v_case from public.whatsapp_communication_cases where id = v_case.id;

  return jsonb_build_object(
    'case_id', v_case.id,
    'packet_id', p_packet_id,
    'interpretation_id', p_interpretation_id,
    'case_type', v_case.case_type,
    'status', v_case.status,
    'accountability_status', v_case.accountability_status,
    'autonomy_outcome', v_autonomy_outcome,
    'autonomy_decision_id', v_autonomy->>'decision_id',
    'governed_facts', v_autonomy->'governed_facts',
    'readiness', v_autonomy->'readiness',
    'draft_execution', v_draft_execution,
    'clarification', v_clarification,
    'non_order_governance', v_non_order,
    'post_so_correction_guard', v_correction_guard,
    'potential_order_ambiguity', v_potential_order_ambiguity,
    'order_ambiguity_guard', case when coalesce((v_d4 ->> 'ambiguous')::boolean, false) then v_d4 else null end,
    'ai_event_correlation_key', v_event_key,
    'human_decision_required', v_human_decision_required,
    'idempotent_replay', coalesce((v_autonomy->>'idempotent_replay')::boolean, false)
  );
end;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_materialize_stale_packet_case_failover(p_min_age_seconds integer DEFAULT 600, p_limit integer DEFAULT 250)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
declare
  v_role text := coalesce(auth.jwt() ->> 'role', '');
  v_system_actor uuid;
  v_created integer := 0;
  v_resolved_exceptions integer := 0;
  v_case_id uuid;
  v_resolved integer;
  r record;
begin
  if v_role <> 'service_role' then
    raise exception 'trusted WhatsApp failover processor required' using errcode = '42501';
  end if;
  if p_min_age_seconds is null or p_min_age_seconds < 60 or p_min_age_seconds > 86400 then
    raise exception 'packet failover age must be between 60 and 86400 seconds';
  end if;
  if p_limit is null or p_limit < 1 or p_limit > 1000 then
    raise exception 'packet failover limit must be between 1 and 1000';
  end if;

  -- Existing governed system principal; never impersonate a human employee.
  v_system_actor := public.whatsapp_core_c_ensure_system_principal();

  for r in
    select p.id as packet_id
    from public.whatsapp_message_packets p
    where lower(coalesce(p.status, 'open')) = 'open'
      and p.last_message_at is not null
      and p.last_message_at <=
        (statement_timestamp() at time zone 'UTC') - make_interval(secs => p_min_age_seconds)
      and exists (
        select 1
        from public.whatsapp_messages m
        where m.packet_id = p.id
          and lower(m.direction) = 'inbound'
      )
      and not exists (
        select 1
        from public.whatsapp_communication_cases c
        where c.packet_id = p.id
      )
    order by p.last_message_at, p.id
    limit p_limit
    for update skip locked
  loop
    v_case_id := null;
    insert into public.whatsapp_communication_cases (
      packet_id,
      case_type,
      status,
      accountable_team,
      accountability_status,
      next_action,
      next_action_due_at,
      source_channel,
      rule_version
    ) values (
      r.packet_id,
      'UNCLASSIFIED',
      'NEEDS_IDENTITY',
      'OPERATIONS',
      'UNASSIGNED',
      'Manual triage required: automated interpretation has not produced a governed case.',
      statement_timestamp() + interval '1 hour',
      'WHATSAPP',
      'packet-ai-failover-v1'
    )
    on conflict (packet_id) do nothing
    returning id into v_case_id;

    if v_case_id is null then
      continue;
    end if;

    v_created := v_created + 1;

    insert into public.whatsapp_case_events (
      case_id,
      event_type,
      actor_id,
      actor_type,
      correlation_key,
      resulting_state,
      metadata
    ) values (
      v_case_id,
      'PACKET_AI_FAILOVER_MATERIALIZED',
      v_system_actor,
      'SYSTEM',
      'packet-ai-failover:' || r.packet_id::text,
      jsonb_build_object(
        'case_type', 'UNCLASSIFIED',
        'case_status', 'NEEDS_IDENTITY',
        'accountability_status', 'UNASSIGNED'
      ),
      jsonb_build_object(
        'packet_id', r.packet_id,
        'reason', 'PACKET_WITHOUT_CASE_AFTER_GRACE_PERIOD',
        'min_age_seconds', p_min_age_seconds,
        'automatic_commercial_action', false,
        'human_review_required', true
      )
    )
    on conflict (case_id, correlation_key) do nothing;

    insert into public.whatsapp_case_department_tasks(
      case_id, department, task_type, instructions, status, due_at, correlation_key, created_by
    ) values (
      v_case_id, 'OPERATIONS', 'ACCOUNTABLE_RESPONSE_OWNER',
      'This message could not be read automatically. Open the conversation, read it and reply.',
      'OPEN', statement_timestamp() + interval '1 hour',
      'packet-ai-failover-task:' || r.packet_id::text, v_system_actor
    )
    on conflict (case_id, correlation_key) do nothing;

    update public.whatsapp_reconciliation_exceptions e
    set resolved_at = statement_timestamp(),
        resolved_by = v_system_actor,
        resolution = 'FALLBACK_CASE_CREATED'
    where e.resolved_at is null
      and e.exception_type = 'PACKET_WITHOUT_CASE'
      and e.business_object_type = 'whatsapp_message_packets'
      and e.business_object_id = r.packet_id;
    get diagnostics v_resolved = row_count;
    v_resolved_exceptions := v_resolved_exceptions + v_resolved;
  end loop;

  return jsonb_build_object(
    'cases_created', v_created,
    'reconciliation_exceptions_resolved', v_resolved_exceptions,
    'human_review_required', true,
    'automatic_commercial_action', false
  );
end;
$function$;

-- Orders of the last 30 days that are still waiting get their task now. Older ones stay as they are.
do $$
declare r record;
begin
  for r in select c.id from public.whatsapp_communication_cases c
           where c.case_type = 'ORDER' and c.created_at > statement_timestamp() - interval '30 days'
  loop
    perform public.whatsapp_ensure_order_case_task_v1(r.id);
  end loop;
end $$;

commit;
