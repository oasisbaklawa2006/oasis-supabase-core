-- Contract coverage for 20261226110000_dispatch_shipment_progress_view_v1.sql
begin;
select plan(13);

create function pg_temp.progress() returns text language sql as $$
  select consignment_status || '/' || finance_status || '/' || dispatched_qty::text
    from public.b2b_dispatch_shipment_execution_view where consignment_id = 'c1100000-0000-4000-8000-000000000030'
$$;

-- Fixture rows only: triggers are off so each stage can be set directly. The view itself has none.
set local session_replication_role = replica;
insert into auth.users (id, email) values ('c1100000-0000-4000-8000-000000000001', 'c110-dispatch@test.invalid');
insert into public.users (id, role, name, is_active) values ('c1100000-0000-4000-8000-000000000001', 'DISPATCH_MANAGER', 'C110', true);
insert into public.companies (id, business_name, status) values ('c1100000-0000-4000-8000-000000000010', 'C110 Co', 'active');
insert into public.orders (id, company_id, order_number, order_origin, tracking_token, status, sales_order_value, advance_required)
  values ('c1100000-0000-4000-8000-000000000020', 'c1100000-0000-4000-8000-000000000010', 'C110-ORDER', 'MANUAL', 'c110-order', 'packed_ready', 118, 0);
insert into public.b2b_dispatch_consignments (id, consignment_number, order_id, sequence_number, status, dispatch_mode, correlation_id)
  values ('c1100000-0000-4000-8000-000000000030', 'C110-DC-01', 'c1100000-0000-4000-8000-000000000020', 1, 'draft', 'road_transporter', 'c110');

select is(pg_temp.progress(), 'draft/HOLD/0', 'a new shipment is a draft');

insert into public.b2b_dispatch_cartons (id, carton_code, consignment_id, carton_sequence, status, physical_location)
  values ('c1100000-0000-4000-8000-000000000041', 'C110-C1', 'c1100000-0000-4000-8000-000000000030', 1, 'under_packing', 'CONSOLIDATION_ZONE'),
         ('c1100000-0000-4000-8000-000000000042', 'C110-C2', 'c1100000-0000-4000-8000-000000000030', 2, 'under_packing', 'CONSOLIDATION_ZONE');
select is(pg_temp.progress(), 'under_cartonisation/HOLD/0', 'cartons being packed');

update public.b2b_dispatch_cartons set status = 'locked', open_photo_ref = 'x', net_weight = 1, gross_weight = 1.2,
  locked_by = 'c1100000-0000-4000-8000-000000000001', locked_at = now()
 where consignment_id = 'c1100000-0000-4000-8000-000000000030';

insert into public.finance_dpl_receipts (id, order_id, company_id, commercial_version_id, external_dpl_id, dpl_version, dpl_fingerprint,
    dpl_snapshot, finalized_at, received_by, received_role, source_channel, evidence_reference, correlation_id, idempotency_key)
  values ('c1100000-0000-4000-8000-000000000070', 'c1100000-0000-4000-8000-000000000020', 'c1100000-0000-4000-8000-000000000010',
    'c1100000-0000-4000-8000-000000000050', 'C110-DPL', 1, repeat('a', 64),
    '{"carton_ids":["c1100000-0000-4000-8000-0000000000ff"]}', now(), 'c1100000-0000-4000-8000-000000000001', 'FINANCE_EXEC',
    'FINANCE', 'c110://dpl', 'c110-dpl', 'c110-dpl');
insert into public.finance_clearance_events (id, order_id, company_id, proforma_invoice_id, commercial_version_id, clearance_type, decision,
    commercial_value, required_advance, verified_payment_amount, wallet_applied_amount, approved_credit_amount, covered_amount, reason,
    evidence_reference, actor_id, actor_role, source_channel, source_reference, correlation_id, idempotency_key, facts_snapshot, created_at)
  values ('c1100000-0000-4000-8000-000000000090', 'c1100000-0000-4000-8000-000000000020', 'c1100000-0000-4000-8000-000000000010',
    'c1100000-0000-4000-8000-000000000060', 'c1100000-0000-4000-8000-000000000050', 'DISPATCH', 'GRANTED', 118, 0, 118, 0, 0, 118,
    'fixture', 'c110://clear', 'c1100000-0000-4000-8000-000000000001', 'FINANCE_EXEC', 'FINANCE', 'c110', 'c110-clear', 'c110-clear', '{}', now());
select is(pg_temp.progress(), 'under_cartonisation/HOLD/0', 'clearance of other cartons of the order does not clear this shipment');

update public.finance_dpl_receipts set dpl_snapshot = '{"carton_ids":["c1100000-0000-4000-8000-000000000041","c1100000-0000-4000-8000-000000000042"]}'
 where id = 'c1100000-0000-4000-8000-000000000070';
select is(pg_temp.progress(), 'commercially_released/CLEARED/0', 'Finance cleared these cartons');

insert into public.finance_clearance_events (id, order_id, company_id, proforma_invoice_id, commercial_version_id, clearance_type, decision,
    commercial_value, required_advance, verified_payment_amount, wallet_applied_amount, approved_credit_amount, covered_amount, reason,
    evidence_reference, actor_id, actor_role, source_channel, source_reference, correlation_id, idempotency_key, facts_snapshot, created_at)
  select 'c1100000-0000-4000-8000-000000000091', order_id, company_id, proforma_invoice_id, commercial_version_id, clearance_type, 'REVOKED',
    commercial_value, required_advance, verified_payment_amount, wallet_applied_amount, approved_credit_amount, covered_amount, reason,
    evidence_reference, actor_id, actor_role, source_channel, source_reference, 'c110-revoke', 'c110-revoke', facts_snapshot, now() + interval '1 second'
    from public.finance_clearance_events where id = 'c1100000-0000-4000-8000-000000000090';
select is(pg_temp.progress(), 'under_cartonisation/HOLD/0', 'a withdrawn clearance is a hold again');
delete from public.finance_clearance_events where id = 'c1100000-0000-4000-8000-000000000091';

update public.b2b_dispatch_cartons set status = 'ready_to_load' where consignment_id = 'c1100000-0000-4000-8000-000000000030';
select is(pg_temp.progress(), 'ready_to_load/CLEARED/0', 'every carton ready to load');

insert into public.b2b_dispatch_consignment_lines (id, consignment_id, order_item_id, product_id, product_code, uom, original_order_qty, selected_qty, accepted_ready_qty, packed_qty)
  values ('c1100000-0000-4000-8000-000000000033', 'c1100000-0000-4000-8000-000000000030', gen_random_uuid(), gen_random_uuid(), 'C110', 'pack', 5, 5, 5, 5);
insert into public.b2b_dispatch_carton_items (carton_id, consignment_line_id, order_item_id, product_id, product_code, barcode_value, batch_lot, uom, quantity)
  select carton_id, line.id, line.order_item_id, line.product_id, 'C110', 'C110-BAR', 'B1', 'pack', quantity
    from public.b2b_dispatch_consignment_lines line,
      (values ('c1100000-0000-4000-8000-000000000041'::uuid, 2), ('c1100000-0000-4000-8000-000000000042'::uuid, 3)) packed(carton_id, quantity)
   where line.id = 'c1100000-0000-4000-8000-000000000033';
update public.b2b_dispatch_cartons set status = 'handed_over' where id = 'c1100000-0000-4000-8000-000000000041';
select is(pg_temp.progress(), 'loaded/CLEARED/2', 'one of two cartons is out');
update public.b2b_dispatch_cartons set status = 'handed_over' where id = 'c1100000-0000-4000-8000-000000000042';
select is(pg_temp.progress(), 'dispatched/CLEARED/5', 'every carton is out');

update public.b2b_dispatch_consignments set status = 'cancelled' where id = 'c1100000-0000-4000-8000-000000000030';
select is(pg_temp.progress(), 'cancelled/CLEARED/5', 'a status stored on the consignment wins');
set local session_replication_role = default;

select ok((select 'security_invoker=true' = any (reloptions) from pg_class where oid = 'public.b2b_dispatch_shipment_execution_view'::regclass),
  'the view keeps the caller''s row access');
select ok(not has_table_privilege('anon', 'public.b2b_dispatch_shipment_execution_view', 'SELECT'), 'anonymous users cannot read it');
select ok(has_table_privilege('authenticated', 'public.b2b_dispatch_shipment_execution_view', 'SELECT'), 'staff can read it');

select set_config('request.jwt.claims', '{"sub":"c1100000-0000-4000-8000-000000000099","role":"authenticated"}', true);
set local role authenticated;
select is_empty($$ select 1 from public.b2b_dispatch_shipment_execution_view $$, 'someone who is not staff sees no shipment');
reset role;

select * from finish();
rollback;
