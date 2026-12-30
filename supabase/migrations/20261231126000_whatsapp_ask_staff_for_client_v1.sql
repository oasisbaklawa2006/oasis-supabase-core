-- An order sent in by a staff member with no customer yet asks for the customer, not a delivery address.
-- The answer is recorded on the case for staff to apply; it does not choose the customer by itself.
create or replace function public.whatsapp_enqueue_autonomy_clarification_v1(
  p_autonomy_decision_id uuid,
  p_draft_reply text default null
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, auth
as $$
declare
  v_decision public.whatsapp_order_autonomy_decisions%rowtype;
  v_case public.whatsapp_communication_cases%rowtype;
  v_packet public.whatsapp_message_packets%rowtype;
  v_contact public.whatsapp_contacts%rowtype;
  v_auth public.whatsapp_case_recipient_authorizations%rowtype;
  v_field text;
  v_question text;
  v_key text;
  v_clarification public.whatsapp_case_clarifications%rowtype;
  v_reply public.whatsapp_operator_reply_outbox%rowtype;
  v_revision bigint;
  v_principal uuid;
begin
  if coalesce(auth.jwt() ->> 'role', '') <> 'service_role' then
    raise exception 'CORE_C_SERVICE_ROLE_REQUIRED' using errcode = '42501';
  end if;

  v_principal := public.whatsapp_core_c_ensure_system_principal();

  select * into v_decision
  from public.whatsapp_order_autonomy_decisions
  where id = p_autonomy_decision_id;
  if not found or v_decision.autonomy_outcome <> 'CLARIFICATION_REQUIRED' then
    raise exception 'CORE_C_CLARIFICATION_DECISION_REQUIRED';
  end if;
  if v_decision.case_id is null then
    raise exception 'CORE_C_CASE_REQUIRED';
  end if;

  select * into v_case from public.whatsapp_communication_cases where id = v_decision.case_id for update;
  select * into v_packet from public.whatsapp_message_packets where id = v_decision.packet_id;
  select * into v_contact from public.whatsapp_contacts where id = v_packet.contact_id;

  if v_case.case_type <> 'ORDER' then
    return jsonb_build_object(
      'case_id', v_case.id,
      'skipped', true,
      'reason', 'CORE_C_CLARIFICATION_ORDER_PATH_ONLY'
    );
  end if;

  v_revision := coalesce(v_case.context_revision, 0);
  v_key := 'core-c:clarification:' || v_decision.interpretation_id::text || ':rev:' || v_revision::text;

  if exists (
    select 1 from public.whatsapp_case_events
    where case_id = v_case.id and correlation_key = 'core-c-clarification-blocked:' || v_key
  ) then
    return jsonb_build_object(
      'case_id', v_case.id,
      'routed_to_human_review', true,
      'reason', 'CORE_C_UNRESOLVED_BLOCKING_REASON',
      'blocking_reasons', to_jsonb(v_decision.blocking_reasons),
      'idempotent_replay', true
    );
  end if;

  if exists (
    select 1 from public.whatsapp_case_events
    where case_id = v_case.id and correlation_key = 'core-c-clarification:' || v_key
  ) then
    select * into v_clarification
    from public.whatsapp_case_clarifications
    where case_id = v_case.id and correlation_key = 'core-c:' || v_key;
    select * into v_reply
    from public.whatsapp_operator_reply_outbox
    where packet_id = v_decision.packet_id and idempotency_key = v_key;
    return jsonb_build_object(
      'case_id', v_case.id,
      'clarification_id', v_clarification.id,
      'reply_id', v_reply.id,
      'idempotent_replay', true
    );
  end if;

  v_auth := public.whatsapp_core_c_ensure_submitting_sender_authorization(v_case.id);

  begin
    v_field := public.whatsapp_core_c_derive_clarification_field(v_decision.blocking_reasons);
  exception
    when sqlstate 'CR001' then
      update public.whatsapp_communication_cases
      set status = case
            when status in ('OPEN', 'NEEDS_IDENTITY') then 'OPEN'
            else status
          end,
          next_action = coalesce(
            nullif(btrim(next_action), ''),
            'Human or department review required: unresolved blocking reason'
          ),
          next_action_due_at = coalesce(
            next_action_due_at,
            statement_timestamp() + interval '1 day'
          ),
          updated_at = statement_timestamp()
      where id = v_case.id;

      insert into public.whatsapp_case_events(
        case_id, event_type, actor_type, correlation_key, resulting_state, metadata
      ) values (
        v_case.id, 'AUTONOMOUS_CLARIFICATION_BLOCKED', 'SYSTEM',
        'core-c-clarification-blocked:' || v_key,
        jsonb_build_object(
          'status', 'OPEN',
          'blocking_reasons', v_decision.blocking_reasons,
          'context_revision', v_revision
        ),
        jsonb_build_object(
          'autonomy_decision_id', v_decision.id,
          'reason', 'CORE_C_UNRESOLVED_BLOCKING_REASON',
          'automatic_action_authority', 'HUMAN_OR_DEPARTMENT_REVIEW_REQUIRED'
        )
      )
      on conflict (case_id, correlation_key) do nothing;

      return jsonb_build_object(
        'case_id', v_case.id,
        'routed_to_human_review', true,
        'reason', 'CORE_C_UNRESOLVED_BLOCKING_REASON',
        'blocking_reasons', to_jsonb(v_decision.blocking_reasons),
        'idempotent_replay', false
      );
  end;

  -- A staff member passing on an order is asked whose it is. Without this, "branch needs a customer" read as a
  -- missing branch, and they were asked for a delivery address.
  if 'unresolved_customer' = any (coalesce(v_decision.blocking_reasons, '{}'::text[]))
     and public.whatsapp_contact_is_verified_staff(v_contact.id) then
    v_field := 'CUSTOMER';
  end if;

  -- Product questions are held: the AI's product list is incomplete, and an open
  -- question made the sender's next message count as its answer. Staff ask instead.
  if v_field = 'PRODUCT' then
    update public.whatsapp_communication_cases
    set next_action = 'Staff to confirm the product with the customer',
        next_action_due_at = coalesce(next_action_due_at, statement_timestamp() + interval '1 day'),
        updated_at = statement_timestamp()
    where id = v_case.id;

    insert into public.whatsapp_case_events(
      case_id, event_type, actor_type, correlation_key, resulting_state, metadata
    ) values (
      v_case.id, 'AUTONOMOUS_CLARIFICATION_HELD', 'SYSTEM',
      'core-c-clarification-held:' || v_key,
      jsonb_build_object('status', v_case.status, 'context_revision', v_revision),
      jsonb_build_object(
        'autonomy_decision_id', v_decision.id,
        'field_name', v_field,
        'reason', 'CORE_C_PRODUCT_QUESTION_HELD'
      )
    )
    on conflict (case_id, correlation_key) do nothing;

    return jsonb_build_object(
      'case_id', v_case.id,
      'routed_to_human_review', true,
      'reason', 'CORE_C_PRODUCT_QUESTION_HELD'
    );
  end if;

  v_question := public.whatsapp_core_c_minimum_clarification_question(v_field);

  insert into public.whatsapp_case_clarifications(
    case_id, field_name, question, recipient_authorization_id, status,
    due_at, next_follow_up_at, asked_by, correlation_key
  ) values (
    v_case.id, v_field, v_question, v_auth.id, 'OPEN',
    statement_timestamp() + interval '1 day',
    statement_timestamp() + interval '1 day',
    v_principal,
    'core-c:' || v_key
  ) returning * into v_clarification;

  v_reply := public.enqueue_governed_whatsapp_autonomous_reply(
    v_decision.packet_id, v_contact.id,
    '+' || regexp_replace(v_contact.phone_number, '\D', '', 'g'),
    v_question, v_key, 'AUTONOMY_CLARIFICATION',
    v_decision.potential_order_id, v_case.id, v_clarification.id, '{}'::text[]
  );

  update public.whatsapp_case_clarifications
  set source_outbound_message_id = v_reply.id
  where id = v_clarification.id;

  update public.whatsapp_communication_cases
  set status = 'AWAITING_CUSTOMER',
      next_action = 'Await customer clarification: ' || v_field,
      next_action_due_at = statement_timestamp() + interval '1 day',
      updated_at = statement_timestamp()
  where id = v_case.id;

  insert into public.whatsapp_case_events(
    case_id, event_type, actor_type, correlation_key, resulting_state, metadata
  ) values (
    v_case.id, 'AUTONOMOUS_CLARIFICATION_RELEASED', 'SYSTEM',
    'core-c-clarification:' || v_key,
    jsonb_build_object(
      'status', 'AWAITING_CUSTOMER',
      'field_name', v_field,
      'context_revision', v_revision
    ),
    jsonb_build_object(
      'autonomy_decision_id', v_decision.id,
      'clarification_id', v_clarification.id,
      'reply_id', v_reply.id,
      'question', v_question,
      'verification_method', v_auth.verification_method
    )
  );

  return jsonb_build_object(
    'case_id', v_case.id,
    'clarification_id', v_clarification.id,
    'reply_id', v_reply.id,
    'field_name', v_field,
    'idempotent_replay', false
  );
end;
$$;

revoke all on function public.whatsapp_enqueue_autonomy_clarification_v1(uuid, text) from public, anon, authenticated;
grant execute on function public.whatsapp_enqueue_autonomy_clarification_v1(uuid, text) to service_role;
