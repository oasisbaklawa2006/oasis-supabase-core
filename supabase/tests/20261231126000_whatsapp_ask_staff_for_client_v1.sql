begin;
-- Proofs for 20261231126000_whatsapp_ask_staff_for_client_v1.sql
select plan(3);

select set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
select public.whatsapp_core_c_ensure_system_principal();

insert into auth.users (id, email) values ('d3000000-0000-0000-0000-000000000021', 'wa926-staff@example.test');
insert into public.users (id, email, full_name, role, phone, is_active) values
  ('d3000000-0000-0000-0000-000000000021', 'wa926-staff@example.test', 'WA926 Staff', 'SALES_EXECUTIVE', '9826000033', true);
insert into public.whatsapp_contacts(id, phone_number, customer_name) values
  ('d3000000-0000-0000-0000-000000000301', '919826000033', 'Staff Sender');
insert into public.whatsapp_message_packets(
  id, contact_id, stitched_content, fragment_count, first_message_at, last_message_at, status
) values (
  'd3000000-0000-0000-0000-000000000311', 'd3000000-0000-0000-0000-000000000301',
  '[]'::jsonb, 1, statement_timestamp(), statement_timestamp(), 'open'
);
insert into public.whatsapp_communication_cases(
  id, packet_id, case_type, status, source_channel, rule_version
) values (
  'd3000000-0000-0000-0000-000000000321', 'd3000000-0000-0000-0000-000000000311',
  'ORDER', 'OPEN', 'WHATSAPP', 'packet-ai-b2b-v1'
);
insert into public.whatsapp_case_identities(
  id, case_id, identity_role, party_type, party_id, resolution_status, phone_e164
) values (
  'd3000000-0000-0000-0000-000000000331', 'd3000000-0000-0000-0000-000000000321',
  'SUBMITTING_SENDER', 'CONTACT', 'd3000000-0000-0000-0000-000000000301', 'SUGGESTED', '919826000033'
);
insert into public.whatsapp_packet_ai_interpretations(
  id, packet_id, content_fingerprint, provider_message_ids, interpretation, model_version
) values (
  'd3000000-0000-0000-0000-000000000411', 'd3000000-0000-0000-0000-000000000311',
  'fp-ask-staff', array['prov-ask-staff'],
  '{"confidence":0.9,"conclusion":{"intent":"NEW_ORDER"}}'::jsonb, 'test-model-v1'
);
insert into public.whatsapp_order_autonomy_decisions(
  id, packet_id, interpretation_id, case_id, potential_order_id,
  autonomy_outcome, blocking_reasons, evaluated_at
) values (
  'd3000000-0000-0000-0000-000000000401', 'd3000000-0000-0000-0000-000000000311',
  'd3000000-0000-0000-0000-000000000411', 'd3000000-0000-0000-0000-000000000321',
  null, 'CLARIFICATION_REQUIRED', array['unresolved_customer', 'branch_requires_customer'], statement_timestamp()
);

select is(
  public.whatsapp_enqueue_autonomy_clarification_v1('d3000000-0000-0000-0000-000000000401')->>'field_name',
  'CUSTOMER', 'staff are asked whose order it is'
);
select matches(
  (select question from public.whatsapp_case_clarifications where case_id = 'd3000000-0000-0000-0000-000000000321'),
  'which customer', 'the question names the customer, not an address'
);
select is(
  (select company_id from public.whatsapp_communication_cases where id = 'd3000000-0000-0000-0000-000000000321'),
  null::uuid, 'asking does not choose a customer'
);

select * from finish();
rollback;
