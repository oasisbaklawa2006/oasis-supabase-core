begin;
-- Behavioural + contract test for 20261215120000_wa_recovery_02_order_ambiguity_non_order_skip_and_persona.
-- Rollback-only. Fixtures mirror the production shape (one potential order per inbound message).
select plan(38);

-- ---------------------------------------------------------------- fixtures
insert into auth.users (id, email) values ('86620000-0000-0000-0000-000000000001', 'wa-recovery2@example.test');
insert into public.users (id, email, full_name, role)
values ('86620000-0000-0000-0000-000000000001', 'wa-recovery2@example.test', 'WA Recovery', 'admin');
insert into public.whatsapp_intelligence_knowledge_snapshots (
  id, schema_version, lifecycle, knowledge, content_checksum, created_by, reviewed_by, reviewed_at, approved_by, approved_at
) values (
  '86620000-0000-0000-0000-000000000010', 'wa-knowledge/v1', 'APPROVED', '{"terminology":{},"aliases":{}}'::jsonb,
  'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd',
  '86620000-0000-0000-0000-000000000001', '86620000-0000-0000-0000-000000000001', statement_timestamp(),
  '86620000-0000-0000-0000-000000000001', statement_timestamp());
select set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
select public.whatsapp_activate_intelligence_knowledge_snapshot('86620000-0000-0000-0000-000000000010');

-- four contacts: 1 ambiguous/no SO (end to end), 2 ambiguous/no SO (helper), 3 ambiguous with an SO, 4 single, 5 none
insert into public.whatsapp_contacts(id, phone_number, customer_name)
select ('86620000-0000-0000-0000-0000000003' || lpad(n::text, 2, '0'))::uuid, '91967000000' || n, 'wa-recovery ' || n
from generate_series(1, 5) n;

insert into public.whatsapp_inbound_messages(id, provider_message_id, sender_phone, message_body, message_type, received_at)
select ('86620000-0000-0000-0000-0000000004' || lpad((n * 10 + k)::text, 2, '0'))::uuid,
       'wa-rec2-' || n || '-' || k, '91967000000' || n,
       case k when 1 then 'Hi' else 'Please send catalog' end, 'text', statement_timestamp() + (k || ' seconds')::interval
from generate_series(1, 4) n, generate_series(1, 2) k;

insert into public.whatsapp_messages(id, contact_id, direction, message_type, content, provider, provider_message_id, status, message_timestamp, created_at)
select ('86620000-0000-0000-0000-0000000005' || lpad((n * 10 + k)::text, 2, '0'))::uuid,
       ('86620000-0000-0000-0000-0000000003' || lpad(n::text, 2, '0'))::uuid,
       'inbound', 'text', case k when 1 then 'Hi' else 'Please send catalog' end, 'click2api',
       'wa-rec2-' || n || '-' || k, 'received', statement_timestamp() + (k || ' seconds')::interval, statement_timestamp()
from generate_series(1, 4) n, generate_series(1, 2) k;

select lives_ok($$
  select public.stitch_whatsapp_messages_atomic(
    ('86620000-0000-0000-0000-0000000003' || lpad(n::text, 2, '0'))::uuid,
    array[('86620000-0000-0000-0000-0000000005' || lpad((n * 10 + 1)::text, 2, '0'))::uuid,
          ('86620000-0000-0000-0000-0000000005' || lpad((n * 10 + 2)::text, 2, '0'))::uuid], 300)
  from generate_series(1, 4) n
$$, 'four two-message packets are stitched');

-- One potential order per inbound message (the production shape), plus the evidence rows linking them.
set local session_replication_role = replica;
insert into public.whatsapp_potential_orders(
  id, source_message_id, provider_message_id, sender_key, source_fingerprint, state, disposition,
  first_received_at, last_evidence_at, sales_order_id, sales_order_draft_id, domain, queue, sla_state)
select ('86620000-0000-0000-0000-0000000006' || lpad((n * 10 + k)::text, 2, '0'))::uuid,
       ('86620000-0000-0000-0000-0000000004' || lpad((n * 10 + k)::text, 2, '0'))::uuid,
       'wa-rec2-' || n || '-' || k, '91967000000' || n, 'fp-wa-rec2-' || n || '-' || k,
       case when n = 3 and k = 1 then 'CONVERTED' else 'FAILED_INTERPRETATION' end,
       case when n = 3 and k = 1 then 'CONVERTED' else 'ACTIVE_PENDING' end,
       statement_timestamp(), statement_timestamp(),
       case when n = 3 and k = 1 then '86620000-0000-0000-0000-000000000901'::uuid end,
       case when n = 3 and k = 1 then '86620000-0000-0000-0000-000000000902'::uuid end,
       'B2B', 'OPERATIONS', 'ON_TIME'
from generate_series(1, 4) n, generate_series(1, 2) k
where not (n = 4 and k = 2);
insert into public.whatsapp_commercial_evidence(
  potential_order_id, source_message_id, packet_id, provider_message_id, sender_key, evidence_kind,
  original_body, original_payload, provider_sent_at, deterministic_sequence)
select ('86620000-0000-0000-0000-0000000006' || lpad((n * 10 + k)::text, 2, '0'))::uuid,
       ('86620000-0000-0000-0000-0000000004' || lpad((n * 10 + k)::text, 2, '0'))::uuid,
       ('86620000-0000-0000-0000-0000000007' || lpad((n * 10 + k)::text, 2, '0'))::uuid,
       'wa-rec2-' || n || '-' || k, '91967000000' || n, 'TEXT', 'x', '{}'::jsonb, statement_timestamp(), k
from generate_series(1, 4) n, generate_series(1, 2) k
where not (n = 4 and k = 2);
set local session_replication_role = origin;

insert into public.whatsapp_packet_ai_interpretations(
  id, packet_id, content_fingerprint, provider_message_ids, interpretation, model_version, knowledge_snapshot_id,
  knowledge_snapshot_schema_version, knowledge_snapshot_content_checksum, interpretation_schema_version,
  prompt_policy_version, resolver_policy_version)
values ('86620000-0000-0000-0000-000000000801',
  (select packet_id from public.whatsapp_messages where provider_message_id = 'wa-rec2-1-1'),
  'fp-wa-rec2-1', array['wa-rec2-1-1', 'wa-rec2-1-2'],
  '{"confidence":0.9,"conclusion":{"intent":"NEW_ORDER","summary":"test","primary_department":"SALES","recommended_action":"Review"}}'::jsonb,
  'test-model-v1', '86620000-0000-0000-0000-000000000010', 'wa-knowledge/v1',
  'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd',
  'wa-interpretation/v1', 'wa-packet-policy/v2', 'core-c-autonomy/v1');
insert into public.whatsapp_packet_ai_interpretations(
  id, packet_id, content_fingerprint, provider_message_ids, interpretation, model_version, knowledge_snapshot_id,
  knowledge_snapshot_schema_version, knowledge_snapshot_content_checksum, interpretation_schema_version,
  prompt_policy_version, resolver_policy_version)
values ('86620000-0000-0000-0000-000000000802',
  (select packet_id from public.whatsapp_messages where provider_message_id = 'wa-rec2-2-1'),
  'fp-wa-rec2-2', array['wa-rec2-2-1', 'wa-rec2-2-2'],
  '{"confidence":0.9,"conclusion":{"intent":"ENQUIRY","summary":"test","primary_department":"SALES","recommended_action":"Review"}}'::jsonb,
  'test-model-v1', '86620000-0000-0000-0000-000000000010', 'wa-knowledge/v1',
  'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd',
  'wa-interpretation/v1', 'wa-packet-policy/v2', 'core-c-autonomy/v1');
insert into public.whatsapp_packet_ai_interpretations(
  id, packet_id, content_fingerprint, provider_message_ids, interpretation, model_version, knowledge_snapshot_id,
  knowledge_snapshot_schema_version, knowledge_snapshot_content_checksum, interpretation_schema_version,
  prompt_policy_version, resolver_policy_version)
values ('86620000-0000-0000-0000-000000000803',
  (select packet_id from public.whatsapp_messages where provider_message_id = 'wa-rec2-3-1'),
  'fp-wa-rec2-3', array['wa-rec2-3-1', 'wa-rec2-3-2'],
  '{"confidence":0.9,"conclusion":{"intent":"NEW_ORDER","summary":"test","primary_department":"SALES","recommended_action":"Review"}}'::jsonb,
  'test-model-v1', '86620000-0000-0000-0000-000000000010', 'wa-knowledge/v1',
  'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd',
  'wa-interpretation/v1', 'wa-packet-policy/v2', 'core-c-autonomy/v1');

-- ---------------------------------------------------------------- order intent, ambiguous potential orders, no sales order
create temporary table wa_rec2_order as
select public.whatsapp_materialize_packet_ai_case(
  (select packet_id from public.whatsapp_messages where provider_message_id = 'wa-rec2-1-1'),
  '86620000-0000-0000-0000-000000000801') as payload;

select is((select payload->>'case_type' from wa_rec2_order), 'ORDER', 'ORDER intent with ambiguous potential orders materializes as an ORDER case instead of failing');
select is((select (payload->>'potential_order_ambiguity')::boolean from wa_rec2_order), true, 'the ambiguity is reported in the materializer result');
select is((select payload->>'autonomy_outcome' from wa_rec2_order), null, 'no autonomy outcome is invented for the ambiguous order');
select is((select (payload->>'human_decision_required')::boolean from wa_rec2_order), true, 'the ambiguous order requires a human decision');
select is(
  (select count(*)::int from public.whatsapp_case_events e
   where e.case_id = (select (payload->>'case_id')::uuid from wa_rec2_order)
     and e.event_type = 'ORDER_POTENTIAL_ORDER_AMBIGUITY_ROUTED'),
  1, 'an audit event records the human-review routing');
select is(
  (select count(*)::int from public.whatsapp_order_autonomy_decisions where case_id = (select (payload->>'case_id')::uuid from wa_rec2_order)),
  0, 'no autonomy decision is written for the ambiguous order');
select is(
  (select count(*)::int from public.orders o join public.whatsapp_potential_orders po on po.sales_order_id = o.id where po.sender_key = '919670000001'),
  0, 'no sales order is created');
select is(
  (select count(*)::int from public.whatsapp_potential_orders where sender_key = '919670000001' and sales_order_id is null and sales_order_draft_id is null),
  2, 'both potential orders are preserved untouched (none selected or merged)');
select lives_ok(
  $$select public.whatsapp_materialize_packet_ai_case(
    (select packet_id from public.whatsapp_messages where provider_message_id = 'wa-rec2-1-1'),
    '86620000-0000-0000-0000-000000000801')$$,
  'replay of the ambiguous order is idempotent');
select is(
  (select count(*)::int from public.whatsapp_case_events e
   where e.case_id = (select (payload->>'case_id')::uuid from wa_rec2_order)
     and e.event_type = 'ORDER_POTENTIAL_ORDER_AMBIGUITY_ROUTED'),
  1, 'replay does not duplicate the audit event');

-- ---------------------------------------------------------------- order intent where a candidate already has a sales order
select throws_ok(
  $$select public.whatsapp_materialize_packet_ai_case(
    (select packet_id from public.whatsapp_messages where provider_message_id = 'wa-rec2-3-1'),
    '86620000-0000-0000-0000-000000000803')$$,
  'P0001', 'multiple potential orders are linked to this communication case',
  'ambiguity where a potential order already has a sales order still fails closed');

-- ---------------------------------------------------------------- non-order intent skips the evaluator
create temporary table wa_rec2_enquiry as
select public.whatsapp_materialize_packet_ai_case(
  (select packet_id from public.whatsapp_messages where provider_message_id = 'wa-rec2-2-1'),
  '86620000-0000-0000-0000-000000000802') as payload;
select is((select payload->>'case_type' from wa_rec2_enquiry), 'ENQUIRY', 'ENQUIRY still materializes as an ENQUIRY case');
select is((select payload->>'autonomy_outcome' from wa_rec2_enquiry), null, 'ENQUIRY mints no autonomy outcome');
select is(
  (select count(*)::int from public.whatsapp_order_autonomy_decisions where case_id = (select (payload->>'case_id')::uuid from wa_rec2_enquiry)),
  0, 'ENQUIRY writes no intent_is_not_commercial_order decision');
select is(
  (select count(*)::int from public.whatsapp_case_events e
   where e.case_id = (select (payload->>'case_id')::uuid from wa_rec2_enquiry)
     and e.event_type = 'NON_ORDER_AUTONOMY_EVALUATION_SKIPPED'),
  1, 'an audit event records the skipped evaluator');
select isnt((select payload->'non_order_governance' from wa_rec2_enquiry), null::jsonb, 'non-order case governance still runs for ENQUIRY');

-- ---------------------------------------------------------------- contract
select is(
  (select prosecdef from pg_proc where oid = 'public.whatsapp_materialize_packet_ai_case(uuid,uuid,uuid,uuid,bigint)'::regprocedure),
  true, 'materializer stays SECURITY DEFINER');
select function_privs_are('public', 'whatsapp_materialize_packet_ai_case', array['uuid','uuid','uuid','uuid','bigint'], 'anon', array[]::text[], 'anon cannot execute the materializer');
select function_privs_are('public', 'whatsapp_materialize_packet_ai_case', array['uuid','uuid','uuid','uuid','bigint'], 'authenticated', array[]::text[], 'authenticated cannot execute the materializer');
select function_privs_are('public', 'whatsapp_materialize_packet_ai_case', array['uuid','uuid','uuid','uuid','bigint'], 'service_role', array['EXECUTE'], 'service_role may execute the materializer');
select ok(
  position('whatsapp_evaluate_and_materialize_order_autonomy' in (select prosrc from pg_proc where oid = 'public.whatsapp_evaluate_and_materialize_order_autonomy(uuid,uuid,uuid,uuid,bigint)'::regprocedure)) > 0
  and position('multiple potential orders' in (select prosrc from pg_proc where oid = 'public.whatsapp_case_potential_order_id(uuid)'::regprocedure)) > 0,
  'the strict resolver and the evaluator remain unchanged authorities');

-- ---------------------------------------------------------------- persona copy
select function_privs_are('public', 'whatsapp_core_c_safe_non_order_receipt', array['text','text','uuid'], 'anon', array[]::text[], 'receipt function stays closed to anon');
select function_privs_are('public', 'whatsapp_core_c_safe_follow_up_receipt', array['text','uuid','numeric','text'], 'authenticated', array[]::text[], 'follow-up receipt stays closed to authenticated');
select function_privs_are('public', 'whatsapp_core_c_safe_follow_up_receipt', array['text','uuid','numeric','text'], 'service_role', array['EXECUTE'], 'follow-up receipt stays executable by service_role');

create temporary table wa_rec2_copy(label text primary key, body text not null);
insert into wa_rec2_copy values
  ('receipt_enquiry', public.whatsapp_core_c_safe_non_order_receipt('ENQUIRY', 'SALES', '86620000-0000-0000-0000-00000000aaaa')),
  ('receipt_unclassified', public.whatsapp_core_c_safe_non_order_receipt('UNCLASSIFIED', null, '86620000-0000-0000-0000-00000000aaaa')),
  ('follow_up_qty', public.whatsapp_core_c_safe_follow_up_receipt('SALES', '86620000-0000-0000-0000-00000000aaaa', 5, 'boxes')),
  ('follow_up_plain', public.whatsapp_core_c_safe_follow_up_receipt(null, '86620000-0000-0000-0000-00000000aaaa', null, null)),
  ('q_client', public.wa3_clarification_question('client_identity')),
  ('q_product', public.wa3_clarification_question('product')),
  ('q_quantity', public.wa3_clarification_question('quantity')),
  ('q_unit', public.wa3_clarification_question('unit_packaging')),
  ('q_address', public.wa3_clarification_question('delivery_address')),
  ('q_terms', public.wa3_clarification_question('payment_terms')),
  ('q_moq', public.wa3_clarification_question('moq_carton')),
  ('q_fallback', public.whatsapp_core_c_minimum_clarification_question('SOMETHING_ELSE')),
  ('ack_plain', public.whatsapp_build_promoted_order_ack_message(null)),
  ('ack_ref', public.whatsapp_build_promoted_order_ack_message('REF-001'));

select is((select count(*)::int from wa_rec2_copy where length(body) between 8 and 4000), 14, 'every customer-facing string is within 8..4000 characters');
select is((select count(*)::int from wa_rec2_copy where body ~* '(price|stock|credit|₹|(^|[^a-z])rate([^a-z]|$)|(^|[^a-z])rs\.?([^a-z]|$))'), 0, 'no string mentions price, stock or credit');
select is((select count(*)::int from wa_rec2_copy where label not in ('ack_ref') and public.wa6_infer_commercial_disclosure(body) <> '{}'::text[]), 0, 'every string passes wa6_infer_commercial_disclosure with no disclosure scope');
select is(public.wa6_infer_commercial_disclosure((select body from wa_rec2_copy where label = 'ack_ref')), array['sales_order']::text[], 'the order-reference acknowledgement discloses only the governed sales_order scope (unchanged contract)');
select ok((select body from wa_rec2_copy where label = 'receipt_enquiry') like 'Hey there%enquiry%sales team%86620000%', 'non-order receipt carries case type, team and case reference');
select ok((select body from wa_rec2_copy where label = 'receipt_unclassified') like '%Your message has landed%customer service team%', 'unclassified receipts say message and default to the customer service team');
select ok((select body from wa_rec2_copy where label = 'follow_up_qty') like '%update (now 5 boxes)!%case 86620000%sales team%', 'follow-up receipt keeps the governed quantity echo');
select ok((select body from wa_rec2_copy where label = 'follow_up_plain') not like '%(now%', 'follow-up receipt omits the quantity echo when unset');
select is((select count(*)::int from wa_rec2_copy where label like 'q\_%' and (body like '%?%' or body like '%!%' or body like '%.')), 8, 'every clarification asks for the missing fact');
select is(public.wa3_clarification_question('unknown_key'), null::text, 'unknown clarification keys still return null');
select is(public.whatsapp_core_c_minimum_clarification_question('PRODUCT'), public.wa3_clarification_question('product'), 'minimum clarification delegates to the canonical question');
select is(public.whatsapp_core_c_minimum_clarification_question('BRANCH'), public.wa3_clarification_question('delivery_address'), 'branch maps to the delivery-address question');
select ok(
  (select body from wa_rec2_copy where label = 'ack_plain') like 'Yay, your order request is in!%'
  and (select body from wa_rec2_copy where label = 'ack_ref') like '%Your reference is REF-001.%',
  'promoted acknowledgement uses the new voice and still echoes only the supplied reference');
select * from finish();
rollback;
