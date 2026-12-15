-- WA-RECOVERY-02: WhatsApp packet materialization recovery and customer-facing voice.
--
-- 1. Order-intent packets whose messages resolve to several potential orders (one per inbound message)
--    no longer fail the dispatch job into AMBIGUOUS_POTENTIAL_ORDERS dead letters. When no candidate has
--    a sales order, the typed ORDER case is routed to governed human review via an audit event. No
--    potential order is ever selected automatically. When any candidate has a sales order the existing
--    strict post-SO correction guard still raises first.
-- 2. Explicit non-order intents (ENQUIRY, SPECIFICATION_QUERY, SPECIFICATION, DELIVERY_QUERY, DISPATCH)
--    skip whatsapp_evaluate_and_materialize_order_autonomy, so intent_is_not_commercial_order /
--    CLARIFICATION_REQUIRED decisions are no longer minted for them. whatsapp_evaluate_and_materialize_
--    order_autonomy itself is unchanged: it stays the strict authority for every other caller.
-- 3. Customer-facing copy is replaced in the deterministic SQL text functions only (warm, curious,
--    info-seeking). Signatures, volatility, search_path and service_role-only grants are preserved. No copy
--    mentions price, stock or credit, and the canonical clarification questions stay the exact strings
--    wa6_infer_commercial_disclosure allow-lists by calling wa3_clarification_question.
-- The materializer body is production's current definition (20261027130000) plus the changes above.
-- ACLs are preserved by CREATE OR REPLACE.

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


revoke all on function public.whatsapp_materialize_packet_ai_case(uuid, uuid, uuid, uuid, bigint)
  from public, anon, authenticated;
grant execute on function public.whatsapp_materialize_packet_ai_case(uuid, uuid, uuid, uuid, bigint)
  to service_role;

-- ---------------------------------------------------------------------------------------------------
-- Persona copy. Signatures unchanged; no commercial terms; every string is within 8..4000 characters.
-- ---------------------------------------------------------------------------------------------------

create or replace function public.whatsapp_core_c_safe_non_order_receipt(
  p_case_type text,
  p_primary_department text,
  p_case_id uuid
)
returns text
language sql
immutable
set search_path = pg_catalog, public
as $$
  select format(
    'Hey there, thanks for reaching out to Oasis Baklawa! 🍯 We have received your %s and our %s team is already on it. Your case reference is %s. While you wait, tell us a little more (what you need, which products, when) and we can help even faster. A real person will reply right here!',
    case
      when upper(btrim(coalesce(p_case_type, ''))) in ('', 'UNCLASSIFIED') then 'message'
      else lower(replace(upper(btrim(p_case_type)), '_', ' '))
    end,
    lower(replace(coalesce(nullif(upper(btrim(p_primary_department)), ''), 'CUSTOMER_SERVICE'), '_', ' ')),
    left(p_case_id::text, 8)
  );
$$;

create or replace function public.whatsapp_core_c_safe_follow_up_receipt(
  p_primary_department text,
  p_case_id uuid,
  p_quantity numeric,
  p_unit text
)
returns text
language sql
immutable
set search_path = pg_catalog, public
as $$
  select format(
    'Got it, thanks a bunch! 🎉 We have noted your update%s and added it to case %s. Our %s team will take a look and reply right here. Got anything else to add? The more detail you share, the smoother it goes!',
    case
      when p_quantity is not null and p_quantity > 0 and p_quantity <= 999999
        and lower(btrim(coalesce(p_unit, ''))) in (
          'boxes', 'box', 'kgs', 'kg', 'cartons', 'carton', 'pieces', 'piece', 'pcs', 'pc', 'packs', 'pack'
        )
        then ' (now ' || trim_scale(p_quantity)::text || ' ' || lower(btrim(p_unit)) || ')'
      else ''
    end,
    left(p_case_id::text, 8),
    lower(replace(coalesce(nullif(upper(btrim(p_primary_department)), ''), 'CUSTOMER_SERVICE'), '_', ' '))
  );
$$;

create or replace function public.wa3_clarification_question(p_field_key text)
returns text
language sql
immutable
set search_path = public, pg_temp
as $$
  select case p_field_key
    when 'client_identity' then 'Quick one: which customer account or business name is this order for? Share it and we will take it from there!'
    when 'product' then 'Which product or SKU would you like? Tell us the name, flavour or pack and we will match it up!'
    when 'quantity' then 'How many would you like? Just send us the number and we will note it down!'
    when 'unit_packaging' then 'And is that in pieces, packs, boxes, or cartons? Tell us which one so nothing gets mixed up!'
    when 'delivery_address' then 'Where should we send this? Please share the full delivery address, including the area and pin code.'
    when 'payment_terms' then 'Which payment terms have you agreed with us for this order? A quick note is all we need!'
    when 'moq_carton' then 'Could you confirm the carton quantity for this item? We want to get the pack size just right!'
  end
$$;

create or replace function public.whatsapp_core_c_minimum_clarification_question(
  p_field_name text,
  p_ai_draft_reply text default null
)
returns text
language sql
immutable
set search_path = pg_catalog, public
as $$
  select coalesce(
    public.wa3_clarification_question(
      case upper(btrim(coalesce(p_field_name, '')))
        when 'CUSTOMER' then 'client_identity'
        when 'BRANCH' then 'delivery_address'
        when 'PRODUCT' then 'product'
        when 'QUANTITY' then 'quantity'
        when 'UOM_PACK' then 'unit_packaging'
        when 'CORRECTION' then 'quantity'
        else null
      end
    ),
    'Thanks for the message! Could you tell us a little more about what you need so we can point you to the right person?'
  );
$$;

-- The promoted-order acknowledgement text lives in whatsapp_build_promoted_order_ack_message(); the
-- payload resolver (whatsapp_core_c_resolve_promoted_ack_payload) only calls it, so its disclosure
-- and scope logic stays untouched and inherits the new voice.
create or replace function public.whatsapp_build_promoted_order_ack_message(
  p_order_number text default null
)
returns text
language sql
immutable
set search_path = pg_catalog, public
as $$
  select case
    when nullif(btrim(p_order_number), '') is null then
      'Yay, your order request is in! 🥳 We have registered it for processing and our team is on it. If we need anything else we will ping you right here. Feel free to tell us about any special wishes!'
    else
      'Yay, your order request is in! 🥳 We have registered it for processing. Your reference is '
      || btrim(p_order_number)
      || '. Our team is on it and will ping you right here if we need anything else. Feel free to tell us about any special wishes!'
  end;
$$;
