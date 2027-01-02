-- Contract test for 20270102180000_cargo_booking_foundation_v1.sql
begin;

select plan(33);

select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'public.logistics_providers'::regclass, 'public.freight_quotes'::regclass,
  'public.order_freight_selections'::regclass, 'public.shipment_tracking_events'::regclass)), 'RLS on all four tables');
select ok(not has_table_privilege('authenticated', 'public.freight_quotes', 'INSERT'), 'signed-in users cannot write quotes');
select ok(not has_table_privilege('authenticated', 'public.order_freight_selections', 'UPDATE'), 'signed-in users cannot edit a selection directly');
select ok(not has_table_privilege('authenticated', 'public.shipment_tracking_events', 'INSERT'), 'signed-in users cannot write tracking');
select ok((select relrowsecurity from pg_class where oid = 'public.logistics_webhook_inbox'::regclass), 'RLS on the webhook inbox');
select ok(not has_table_privilege('authenticated', 'public.logistics_webhook_inbox', 'INSERT'), 'signed-in users cannot forge a webhook event');
select ok(not has_function_privilege('anon', 'public.customer_select_freight_quote_v1(uuid,boolean)', 'EXECUTE'), 'anon cannot select a quote');
select is((select count(*)::int from public.logistics_providers where is_active), 0, 'providers start inactive');

create temp table _ids (k text primary key, v uuid);
grant all on _ids to public;
do $$
declare v_a uuid; v_b uuid; v_ua uuid := gen_random_uuid(); v_ub uuid := gen_random_uuid();
  v_order uuid := gen_random_uuid(); v_d uuid; v_q1 uuid := gen_random_uuid(); v_q2 uuid := gen_random_uuid(); v_q3 uuid := gen_random_uuid();
begin
  set local session_replication_role = replica;
  insert into public.companies (business_name, status) values ('Cargo Co A', 'active') returning id into v_a;
  insert into public.companies (business_name, status) values ('Cargo Co B', 'active') returning id into v_b;
  insert into auth.users (id, email) values (v_ua, 'cargo-a@example.com'), (v_ub, 'cargo-b@example.com');
  insert into public.profiles (id, company_id, role, is_approved, status, email) values
    (v_ua, v_a, 'b2b_buyer', true, 'approved', 'cargo-a@example.com'),
    (v_ub, v_b, 'b2b_buyer', true, 'approved', 'cargo-b@example.com');
  insert into public.orders (id, company_id, order_number, order_origin) values (v_order, v_a, 'CARGO-TEST-1', 'CUSTOMER_APP');
  update public.logistics_providers set is_active = true where code = 'delhivery';
  select id into v_d from public.logistics_providers where code = 'delhivery';
  insert into public.freight_quotes (id, order_id, provider_id, service_code, carrier_name, transport_mode, transit_days, freight_amount, insurance_premium, insurance_terms, expires_at) values
    (v_q1, v_order, v_d, 'surface', 'Delhivery', 'surface', 4, 500, 50, 'Carrier cover', now() + interval '1 day'),
    (v_q2, v_order, v_d, 'air', 'Delhivery', 'air', 1, 900, null, null, now() + interval '1 day'),
    (v_q3, v_order, v_d, 'old', 'Delhivery', 'surface', 4, 100, null, null, now() - interval '1 minute');
  insert into public.customer_saved_transporters (id, company_id, transporter_name, account_number, is_active) values
    (md5('own-a')::uuid, v_a, 'Own Roadlines', 'AC-1', true),
    (md5('off-a')::uuid, v_a, 'Old Carrier', null, false),
    (md5('own-b')::uuid, v_b, 'Other Roadlines', null, true);
  insert into _ids values ('own', md5('own-a')::uuid), ('off', md5('off-a')::uuid), ('own_b', md5('own-b')::uuid), ('ua', v_ua), ('ub', v_ub), ('order', v_order), ('prov', v_d), ('q1', v_q1), ('q2', v_q2), ('q3', v_q3);
  set local session_replication_role = origin;
end $$;

create or replace function pg_temp.act_as(p_uid uuid) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid::text, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', p_uid::text, true);
end $$;
create or replace function pg_temp.id(p text) returns uuid language sql as $$ select v from _ids where k = p $$;

select pg_temp.act_as(pg_temp.id('ua'));
select is((select count(*)::int from public.customer_freight_quotes_v1(pg_temp.id('order'))), 2, 'expired quote hidden');
select is((select quote_id from public.customer_freight_quotes_v1(pg_temp.id('order')) limit 1), pg_temp.id('q1'), 'cheapest first');
select is((select insurance_premium from public.customer_select_freight_quote_v1(pg_temp.id('q1'), true)), 50.00, 'selection with cover copies the premium');
select is((select insurance_selected from public.customer_freight_quotes_v1(pg_temp.id('order')) where is_selected), true, 'selection is reported');
select is((select insurance_premium from public.customer_select_freight_quote_v1(pg_temp.id('q2'), false)), 0.00, 'choice can be changed before dispatch');
select is((select count(*)::int from public.order_freight_selections where order_id = pg_temp.id('order')), 1, 'one choice per order');
select throws_like($$select * from public.customer_select_freight_quote_v1(pg_temp.id('q2'), true)$$, 'BUYER_FREIGHT_INSURANCE_UNAVAILABLE%', 'cover cannot be added where the provider has none');
select throws_like($$select * from public.customer_select_freight_quote_v1(pg_temp.id('q3'), false)$$, 'BUYER_FREIGHT_QUOTE_EXPIRED%', 'expired quote rejected');

select is((select transporter_name from public.customer_select_own_transporter_v1(pg_temp.id('order'), pg_temp.id('own'))), 'Own Roadlines', 'own transporter can be chosen');
select results_eq($$select choice, transporter_name, account_number, locked from public.customer_delivery_choice_v1(pg_temp.id('order'))$$,
  $$values ('own_transporter'::text, 'Own Roadlines'::text, 'AC-1'::text, false)$$, 'own transporter replaces the quote');
select is((select count(*)::int from public.customer_freight_quotes_v1(pg_temp.id('order')) where is_selected), 0, 'no quote stays selected');
select throws_like($$select * from public.customer_select_own_transporter_v1(pg_temp.id('order'), pg_temp.id('off'))$$, 'BUYER_FREIGHT_TRANSPORTER_NOT_FOUND%', 'inactive transporter rejected');
select throws_like($$select * from public.customer_select_own_transporter_v1(pg_temp.id('order'), pg_temp.id('own_b'))$$, 'BUYER_FREIGHT_TRANSPORTER_NOT_FOUND%', 'another company''s transporter rejected');
select is((select insurance_premium from public.customer_select_freight_quote_v1(pg_temp.id('q2'), false)), 0.00, 'can switch back to a quote');

select pg_temp.act_as(pg_temp.id('ub'));
select throws_like($$select * from public.customer_freight_quotes_v1(pg_temp.id('order'))$$, 'BUYER_FREIGHT_ORDER_NOT_FOUND%', 'other company cannot list quotes');
select throws_like($$select * from public.customer_select_freight_quote_v1(pg_temp.id('q1'), false)$$, 'BUYER_FREIGHT_QUOTE_NOT_FOUND%', 'other company cannot select');
select throws_like($$select * from public.customer_shipment_tracking_v1(pg_temp.id('order'))$$, 'BUYER_FREIGHT_ORDER_NOT_FOUND%', 'other company cannot read tracking');
select throws_like($$select * from public.customer_delivery_choice_v1(pg_temp.id('order'))$$, 'BUYER_FREIGHT_ORDER_NOT_FOUND%', 'other company cannot read the choice');

insert into public.shipment_tracking_events (order_id, provider_id, tracking_number, status, occurred_at, external_event_id)
values (pg_temp.id('order'), pg_temp.id('prov'), 'LR1', 'booked', now() - interval '1 hour', 'e1'),
       (pg_temp.id('order'), pg_temp.id('prov'), 'LR1', 'picked_up', now(), 'e2');
select throws_ok($$insert into public.shipment_tracking_events (order_id, provider_id, tracking_number, status, occurred_at, external_event_id)
  values (pg_temp.id('order'), pg_temp.id('prov'), 'LR1', 'booked', now(), 'e1')$$, '23505', null, 'a replayed provider event is not stored twice');

select pg_temp.act_as(pg_temp.id('ua'));
select is((select status from public.customer_shipment_tracking_v1(pg_temp.id('order')) limit 1), 'picked_up', 'latest event first');
select throws_like($$select * from public.customer_select_freight_quote_v1(pg_temp.id('q1'), false)$$, 'BUYER_FREIGHT_LOCKED%', 'choice locks once booked');
select is((select count(*)::int from public.customer_freight_quotes_v1(pg_temp.id('order')) where is_selected), 1, 'chosen quote still shown');
select throws_like($$select * from public.customer_select_own_transporter_v1(pg_temp.id('order'), pg_temp.id('own'))$$, 'BUYER_FREIGHT_LOCKED%', 'own transporter locks once booked');
select is((select locked from public.customer_delivery_choice_v1(pg_temp.id('order'))), true, 'lock is reported');

update public.logistics_providers set is_active = false;
select is((select count(*)::int from public.customer_freight_quotes_v1(pg_temp.id('order'))), 1, 'inactive provider leaves only the chosen quote');

select * from finish();
rollback;
