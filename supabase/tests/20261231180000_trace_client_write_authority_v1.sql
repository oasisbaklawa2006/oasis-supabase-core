-- Contract for 20261231180000_trace_client_write_authority_v1.sql
begin;
create extension if not exists pgtap with schema extensions;
select plan(21);

select ok(not has_function_privilege('anon', 'public.trace_create_carton_v1(jsonb)', 'EXECUTE'), 'anon cannot create cartons');
select ok(has_function_privilege('authenticated', 'public.trace_create_carton_v1(jsonb)', 'EXECUTE'), 'signed-in users can call it');
select ok(not has_table_privilege('authenticated', 'public.ols_cartons', 'INSERT'), 'the table stays closed to direct writes');

insert into auth.users (id, email) values
 ('a2000000-0000-4000-8000-000000000001', 'trace-packer@test.local'),
 ('a2000000-0000-4000-8000-000000000002', 'trace-buyer@test.local');
insert into public.users (id, email, role, is_active) values
 ('a2000000-0000-4000-8000-000000000001', 'trace-packer@test.local', 'admin', true)
 on conflict (id) do update set role = excluded.role, is_active = true;
set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"a2000000-0000-4000-8000-000000000002","role":"authenticated"}', true);
select throws_like($$ select public.trace_create_carton_v1('{"carton_no":"T-1","order_ref":"SO-T"}') $$, 'NOT_AUTHORIZED%', 'a buyer cannot create a carton');
select throws_like($$ select public.trace_record_scan_v1('{"scan_value":"x","scan_context":"gate_ctn_so","result":"green"}') $$, 'NOT_AUTHORIZED%', 'a buyer cannot record a scan');

select set_config('request.jwt.claims', '{"sub":"a2000000-0000-4000-8000-000000000001","role":"authenticated"}', true);
select is(public.trace_create_carton_v1('{"carton_no":"T-1","order_ref":"SO-T","carton_index":1,"status":"dispatched","packed_by":"a2000000-0000-4000-8000-000000000002"}')->>'status', 'draft', 'a new carton is always a draft');
select throws_ok($$ select public.trace_create_carton_v1('{"carton_no":"T-1","order_ref":"SO-T","carton_index":2}') $$, '23505', null, 'a repeated carton number is reported as a duplicate');
select is(public.trace_record_print_job_v1('{"command_lang":"TSPL","command_payload":"SIZE 1","status":"confirmed"}')->>'status', 'generated', 'a print job is only ever generated');
select is(public.trace_record_print_log_v1('{"ref_type":"carton","ref_id":"c2000000-0000-4000-8000-000000000001","printed_by":"a2000000-0000-4000-8000-000000000002"}')->>'printed_by', 'a2000000-0000-4000-8000-000000000001', 'the printer of record is the session');
select throws_like($$ select public.trace_record_print_log_v1('{"ref_type":"carton","ref_id":"c2000000-0000-4000-8000-000000000001","is_reprint":true}') $$, 'TRACE_REPRINT_COMMAND_REQUIRED%', 'a reprint cannot bypass approval');
select is(public.trace_record_scan_v1('{"id":"e2000000-0000-4000-8000-000000000001","scan_value":"B","scan_context":"gate_ctn_so","result":"green","metadata":{"central_idempotency_key":"k"}}')->>'user_id', 'a2000000-0000-4000-8000-000000000001', 'a scan is owned by the session');
select is(public.trace_update_scan_sync_v1('e2000000-0000-4000-8000-000000000001', '{"central_sync_status":"failed","central_idempotency_key":"forged"}')->'metadata', '{"central_idempotency_key":"k","central_sync_status":"failed"}'::jsonb, 'only sync notes change');
select is(public.trace_create_reprint_request_v1('{"ref_type":"carton","ref_id":"c2000000-0000-4000-8000-000000000001","reason":"torn","status":"approved"}')->>'status', 'pending', 'a request starts pending');
select is(public.trace_reject_reprint_request_v1((select id from public.ols_reprint_requests where reason = 'torn'), null)->>'status', 'rejected', 'an approver can reject');
select is(public.trace_save_label_template_v1('{"name":"T","label_type":"production","width_mm":50,"height_mm":25}')->>'name', 'T', 'an admin saves a template');
select throws_like($$ select public.trace_record_audit_v1('{"action":"trace_carton_finalized","entity_type":"carton"}') $$, 'TRACE_AUDIT_INVALID%', 'a client cannot write a governed audit action');
select is(public.trace_record_audit_v1('{"action":"print","entity_type":"carton","entity_id":"not-a-uuid","details":{"idempotency_key":"x","a":1}}')->'details', '{"a":1}'::jsonb, 'an ordinary entry is kept without evidence keys');

reset role;
insert into public.products (id, sku, name, category, usage_scope, is_active, net_weight_grams, hsn_code) values
 ('b2000000-0000-4000-8000-000000000001', 'OAS-TRACE-TEST-0001', 'Trace test sweet', 'Arabic Sweets', 'sellable', true, 5000, '21069099'),
 ('b2000000-0000-4000-8000-000000000002', 'DRAFT-TRACE002', 'Unapproved', 'Arabic Sweets', 'sellable', true, 1, '21069099');
set local role authenticated;
select set_config('request.jwt.claims', '{"sub":"a2000000-0000-4000-8000-000000000002","role":"authenticated"}', true);
select throws_like($$ select public.trace_refresh_reference_cache_v1() $$, 'TRACE_REFERENCE_AUTHORITY_REQUIRED%', 'a buyer cannot refresh the lists');
select set_config('request.jwt.claims', '{"sub":"a2000000-0000-4000-8000-000000000001","role":"authenticated"}', true);
select lives_ok($$ select public.trace_refresh_reference_cache_v1() $$, 'staff can refresh the lists');
select is((select default_net_weight from public.ols_products_cache where sku = 'OAS-TRACE-TEST-0001'), 5::numeric, 'a sellable product appears with its weight in kg');
select is((select count(*)::int from public.ols_products_cache where sku like 'DRAFT-%'), 0, 'unapproved codes are left out');

select * from finish();
rollback;
