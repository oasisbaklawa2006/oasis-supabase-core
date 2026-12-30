begin;
-- Proofs for 20261231120000_whatsapp_hold_product_question_v1.sql
select plan(5);

select set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
select public.whatsapp_core_c_ensure_system_principal();

insert into public.whatsapp_contacts(id, phone_number, customer_name) values
  ('d2000000-0000-0000-0000-000000000301', '919820000022', 'Product Question Customer');
insert into public.whatsapp_message_packets(
  id, contact_id, stitched_content, fragment_count, first_message_at, last_message_at, status
) values (
  'd2000000-0000-0000-0000-000000000311', 'd2000000-0000-0000-0000-000000000301',
  '[]'::jsonb, 1, statement_timestamp(), statement_timestamp(), 'open'
);
insert into public.whatsapp_communication_cases(
  id, packet_id, case_type, status, source_channel, rule_version
) values (
  'd2000000-0000-0000-0000-000000000321', 'd2000000-0000-0000-0000-000000000311',
  'ORDER', 'OPEN', 'WHATSAPP', 'packet-ai-b2b-v1'
);
insert into public.whatsapp_case_identities(
  id, case_id, identity_role, party_type, party_id, resolution_status, phone_e164
) values (
  'd2000000-0000-0000-0000-000000000331', 'd2000000-0000-0000-0000-000000000321',
  'SUBMITTING_SENDER', 'CONTACT', 'd2000000-0000-0000-0000-000000000301', 'SUGGESTED', '919820000022'
);
insert into public.whatsapp_packet_ai_interpretations(
  id, packet_id, content_fingerprint, provider_message_ids, interpretation, model_version
) values (
  'd2000000-0000-0000-0000-000000000411', 'd2000000-0000-0000-0000-000000000311',
  'fp-hold-product', array['prov-hold-product'],
  '{"confidence":0.9,"conclusion":{"intent":"NEW_ORDER"}}'::jsonb, 'test-model-v1'
);
insert into public.whatsapp_order_autonomy_decisions(
  id, packet_id, interpretation_id, case_id, potential_order_id,
  autonomy_outcome, blocking_reasons, evaluated_at
) values (
  'd2000000-0000-0000-0000-000000000401', 'd2000000-0000-0000-0000-000000000311',
  'd2000000-0000-0000-0000-000000000411', 'd2000000-0000-0000-0000-000000000321',
  null, 'CLARIFICATION_REQUIRED', array['unresolved_product_line_1'], statement_timestamp()
);

select is(
  public.whatsapp_enqueue_autonomy_clarification_v1('d2000000-0000-0000-0000-000000000401')->>'reason',
  'CORE_C_PRODUCT_QUESTION_HELD',
  'a product question is held for staff'
);
select is(
  (select count(*)::int from public.whatsapp_operator_reply_outbox
   where packet_id = 'd2000000-0000-0000-0000-000000000311'),
  0, 'nothing is queued to the customer'
);
select is(
  (select count(*)::int from public.whatsapp_case_clarifications
   where case_id = 'd2000000-0000-0000-0000-000000000321'),
  0, 'no open question can capture the next message'
);
select is(
  (select status || ' / ' || next_action from public.whatsapp_communication_cases
   where id = 'd2000000-0000-0000-0000-000000000321'),
  'OPEN / Staff to confirm the product with the customer',
  'the case stays open for staff'
);
select lives_ok(
  $$select public.whatsapp_enqueue_autonomy_clarification_v1('d2000000-0000-0000-0000-000000000401')$$,
  'a replay is safe'
);

select * from finish();
rollback;
