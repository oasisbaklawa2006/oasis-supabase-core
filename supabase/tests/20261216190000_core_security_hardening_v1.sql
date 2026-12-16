-- Contract coverage for 20261216190000_core_security_hardening_v1.
begin;
select plan(44);

-- ---------------------------------------------------------------- fixtures
select set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
set local session_replication_role = replica;
insert into auth.users(id, email) values
  ('a1900000-0000-4000-8000-000000000001', 'hardening-admin@example.test'),
  ('a1900000-0000-4000-8000-000000000002', 'hardening-revoked@example.test'),
  ('a1900000-0000-4000-8000-000000000003', 'hardening-deleted@example.test'),
  ('a1900000-0000-4000-8000-000000000005', 'hardening-support@example.test')
on conflict (id) do nothing;
insert into public.users(id, role, is_active, deleted_at) values
  ('a1900000-0000-4000-8000-000000000001', 'ADMIN', true, null),
  ('a1900000-0000-4000-8000-000000000002', 'ADMIN', false, null),
  ('a1900000-0000-4000-8000-000000000003', 'ADMIN', true, now()),
  ('a1900000-0000-4000-8000-000000000005', 'SUPPORT_EXECUTIVE', true, null)
on conflict (id) do update set role = excluded.role, is_active = excluded.is_active, deleted_at = excluded.deleted_at;
insert into public.user_role_map(user_id, role_id)
select u.id, r.id from (values
  ('a1900000-0000-4000-8000-000000000001'::uuid, 'admin'),
  ('a1900000-0000-4000-8000-000000000002'::uuid, 'admin'),
  ('a1900000-0000-4000-8000-000000000003'::uuid, 'admin'),
  ('a1900000-0000-4000-8000-000000000005'::uuid, 'support_executive')
) u(id, role_key) join public.roles r on r.role_key = u.role_key
on conflict (user_id, role_id) do nothing;
insert into public.dead_letter_entries(id, source_application, workload_type, source_table, source_record_id, attempt_count, error_message) values
  ('a1900000-0000-4000-8000-0000000000d1', 'hardening-test', 'wl', 'tbl', 'dl-1', 1, 'boom'),
  ('a1900000-0000-4000-8000-0000000000d2', 'hardening-test', 'wl', 'tbl', 'dl-2', 1, 'boom'),
  ('a1900000-0000-4000-8000-0000000000d3', 'hardening-test', 'wl', 'tbl', 'dl-3', 1, 'boom');
insert into public.products (id, name, category, sku, hsn_code, production_department, is_active) values
  ('a1900000-0000-4000-8000-0000000000b1','Hardening Product','sweets','TEST-HARDEN-A','2106','fusion_sweets',true);
set local session_replication_role = origin;

-- ------------------------------------------------- search_path hygiene
select is(
  (select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prosecdef and p.proconfig = array['search_path=public']
      and p.proname = any (array['activate_company_on_application_approval','approve_b2b_access_request_v2','approve_b2b_trade_application_v1','create_sales_order_draft_atomic','handle_credit_payment','handle_new_user','ingest_whatsapp_inbound_message','link_buyer_on_application_approval','log_cart_failure','notify_admin_new_b2b_application','record_whatsapp_operator_decision','reject_b2b_trade_application_v1','reject_sales_order_draft_atomic','run_month_end_credit_lock','submit_b2b_access_request_v2','submit_b2b_trade_application_v1','submit_sales_order_draft_for_review_atomic','transition_sales_order_draft_status','update_outstanding_on_order','update_sales_order_draft_operator_final'])),
  0, 'no hardened function remains pinned to a bare search_path = public');
select ok((select p.proconfig = array['search_path=public, pg_temp'] from pg_proc p where p.oid = 'public.submit_b2b_access_request_v2(text,text,text,text,text,text,text,text,boolean,boolean)'::regprocedure), 'b2b access request pinned to public, pg_temp');
select ok((select p.proconfig = array['search_path=public, pg_temp'] from pg_proc p where p.oid = 'public.create_sales_order_draft_atomic(jsonb,jsonb,uuid,text,jsonb)'::regprocedure), 'draft create pinned to public, pg_temp');

-- ------------------------------------------- signatures and grants preserved
select ok(has_function_privilege('anon','public.submit_b2b_access_request_v2(text,text,text,text,text,text,text,text,boolean,boolean)','EXECUTE'), 'b2b access request stays anon-callable (public registration)');
select ok(has_function_privilege('anon','public.connect_record_delivery_v1(text,text,text,text,text,text)','EXECUTE'), 'connect delivery ack stays callable (token-gated inside)');
select ok(not has_function_privilege('anon','public.log_cart_failure(uuid,text,text,jsonb)','EXECUTE') and has_function_privilege('authenticated','public.log_cart_failure(uuid,text,text,jsonb)','EXECUTE'), 'log_cart_failure grants unchanged');
select ok(not has_function_privilege('anon','public.resolve_dead_letter_v1(uuid,text,text)','EXECUTE') and has_function_privilege('authenticated','public.resolve_dead_letter_v1(uuid,text,text)','EXECUTE'), 'resolve_dead_letter_v1 grants unchanged');
select ok(not has_function_privilege('anon','public.upsert_product_alias_governed(uuid,text)','EXECUTE') and has_function_privilege('authenticated','public.upsert_product_alias_governed(uuid,text)','EXECUTE'), 'alias governance grants unchanged');
select ok(not has_function_privilege('anon','public.account_is_deactivated_v1()','EXECUTE') and has_function_privilege('authenticated','public.account_is_deactivated_v1()','EXECUTE'), 'deactivation check is authenticated-only');

-- ---------------------------------------------------- is_team_member / account_is_deactivated_v1
select ok(public.is_team_member('a1900000-0000-4000-8000-000000000001'), 'active admin is a team member');
select ok(not public.is_team_member('a1900000-0000-4000-8000-000000000002'), 'deactivated admin (role map retained) is not a team member');
select ok(not public.is_team_member('a1900000-0000-4000-8000-000000000003'), 'soft-deleted admin is not a team member');
select set_config('request.jwt.claims', json_build_object('role', 'authenticated', 'sub', 'a1900000-0000-4000-8000-000000000002')::text, true);
set local request.jwt.claim.sub = 'a1900000-0000-4000-8000-000000000002';
select ok(public.account_is_deactivated_v1(), 'deactivated caller is reported as deactivated');
select ok(not public.trace_reprint_approver_allowed_v1(), 'deactivated admin cannot approve Trace reprints');
select set_config('request.jwt.claims', json_build_object('role', 'authenticated', 'sub', 'a1900000-0000-4000-8000-000000000001')::text, true);
set local request.jwt.claim.sub = 'a1900000-0000-4000-8000-000000000001';
select ok(not public.account_is_deactivated_v1(), 'active caller is not deactivated');
select ok(public.trace_reprint_approver_allowed_v1(), 'active admin can still approve Trace reprints');

-- ---------------------------------------------------- upsert_product_alias_governed
select lives_ok($$select public.upsert_product_alias_governed('a1900000-0000-4000-8000-0000000000b1', 'hardening alias')$$, 'active admin can write a governed alias');
select set_config('request.jwt.claims', json_build_object('role', 'authenticated', 'sub', 'a1900000-0000-4000-8000-000000000002')::text, true);
set local request.jwt.claim.sub = 'a1900000-0000-4000-8000-000000000002';
select throws_ok($$select public.upsert_product_alias_governed('a1900000-0000-4000-8000-0000000000b1', 'revoked alias')$$, '42501', 'ALIAS_WRITE_FORBIDDEN', 'deactivated admin cannot write a governed alias');

-- ---------------------------------------------------- resolve_dead_letter_v1
select set_config('request.jwt.claims', json_build_object('role', 'authenticated', 'sub', 'a1900000-0000-4000-8000-000000000001')::text, true);
set local request.jwt.claim.sub = 'a1900000-0000-4000-8000-000000000001';
select lives_ok($$select public.resolve_dead_letter_v1('a1900000-0000-4000-8000-0000000000d1','resolved','active admin')$$, 'active authenticated admin can resolve a dead letter');
select is((select status from public.dead_letter_entries where id = 'a1900000-0000-4000-8000-0000000000d1'), 'resolved', 'dead letter recorded as resolved');
select set_config('request.jwt.claims', json_build_object('role', 'authenticated', 'sub', 'a1900000-0000-4000-8000-000000000002')::text, true);
set local request.jwt.claim.sub = 'a1900000-0000-4000-8000-000000000002';
select throws_ok($$select public.resolve_dead_letter_v1('a1900000-0000-4000-8000-0000000000d2','resolved','deactivated')$$, '42501', 'administrator or service role required', 'deactivated admin rejected');
select set_config('request.jwt.claims', json_build_object('role', 'authenticated', 'sub', 'a1900000-0000-4000-8000-000000000003')::text, true);
set local request.jwt.claim.sub = 'a1900000-0000-4000-8000-000000000003';
select throws_ok($$select public.resolve_dead_letter_v1('a1900000-0000-4000-8000-0000000000d2','resolved','deleted')$$, '42501', 'administrator or service role required', 'soft-deleted admin rejected');
select set_config('request.jwt.claims', json_build_object('role', 'authenticated', 'sub', 'a1900000-0000-4000-8000-000000000005')::text, true);
set local request.jwt.claim.sub = 'a1900000-0000-4000-8000-000000000005';
select throws_ok($$select public.resolve_dead_letter_v1('a1900000-0000-4000-8000-0000000000d2','resolved','support')$$, '42501', 'administrator or service role required', 'non-admin staff rejected');
select set_config('request.jwt.claims', json_build_object('role', 'authenticated')::text, true);
set local request.jwt.claim.sub = '';
select throws_ok($$select public.resolve_dead_letter_v1('a1900000-0000-4000-8000-0000000000d2','resolved','anonymous')$$, '42501', 'administrator or service role required', 'caller without a subject rejected');
-- Keep the active administrator subject fixed so the role claim alone causes rejection.
select set_config('request.jwt.claims', json_build_object('sub', 'a1900000-0000-4000-8000-000000000001')::text, true);
set local request.jwt.claim.role = '';
set local request.jwt.claim.sub = 'a1900000-0000-4000-8000-000000000001';
select ok(auth.role() is null and public.get_user_role(auth.uid()) = 'ADMIN'
          and not public.account_is_deactivated_v1(), 'missing role fixture is an otherwise eligible active admin');
select throws_ok($$select public.resolve_dead_letter_v1('a1900000-0000-4000-8000-0000000000d2','resolved','no role claim')$$, '42501', 'administrator or service role required', 'active admin without role claim rejected');
select set_config('request.jwt.claims', json_build_object('role', null::text, 'sub', 'a1900000-0000-4000-8000-000000000001')::text, true);
select ok(auth.role() is null, 'explicit JSON null role claim resolves to SQL NULL');
select throws_ok($$select public.resolve_dead_letter_v1('a1900000-0000-4000-8000-0000000000d2','resolved','null role claim')$$, '42501', 'administrator or service role required', 'active admin with null role claim rejected');
select set_config('request.jwt.claims', json_build_object('role', 'anon', 'sub', 'a1900000-0000-4000-8000-000000000001')::text, true);
select is(auth.role(), 'anon', 'unexpected role claim fixture is anon');
select throws_ok($$select public.resolve_dead_letter_v1('a1900000-0000-4000-8000-0000000000d2','resolved','unexpected role claim')$$, '42501', 'administrator or service role required', 'active admin with unexpected role claim rejected');
select is((select status from public.dead_letter_entries where id = 'a1900000-0000-4000-8000-0000000000d2'), 'open', 'rejected callers did not change the entry');
select set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
set local request.jwt.claim.role = 'service_role';
set local request.jwt.claim.sub = '';
select lives_ok($$select public.resolve_dead_letter_v1('a1900000-0000-4000-8000-0000000000d3','discarded','service')$$, 'service_role can still resolve');
select is((select status from public.dead_letter_entries where id = 'a1900000-0000-4000-8000-0000000000d3'), 'discarded', 'service_role transition recorded');

-- ---------------------------------------------------- log_cart_failure
select set_config('request.jwt.claims', json_build_object('role', 'authenticated', 'sub', 'a1900000-0000-4000-8000-000000000005')::text, true);
set local request.jwt.claim.role = 'authenticated';
set local request.jwt.claim.sub = 'a1900000-0000-4000-8000-000000000005';
select lives_ok($$select public.log_cart_failure(null, repeat('m', 5000), repeat('c', 500), jsonb_build_object('blob', repeat('x', 9000)))$$, 'oversized cart failure is accepted but bounded');
select ok((select length(reason) = 500 and new_value->'context' = '{"truncated": true}'::jsonb and length(new_value->>'error_code') = 100
            from public.audit_logs where action_type = 'create_draft_order_failed' and actor_id = 'a1900000-0000-4000-8000-000000000005' order by created_at desc limit 1),
  'stored message, code and context are bounded');
select set_config('request.jwt.claims', json_build_object('role', 'authenticated')::text, true);
set local request.jwt.claim.sub = '';
select throws_ok($$select public.log_cart_failure(null, 'x', 'y', '{}'::jsonb)$$, '42501', 'authentication required', 'cart failure requires a session subject');

-- ---------------------------------------------------- connect_record_delivery_v1
select throws_ok($$select public.connect_record_delivery_v1(repeat('t', 40), 'idem-0001-key', 'catalogue.products', 'fp', 'failure', repeat('e', 129))$$, '22023', 'CONNECT_PAYLOAD_TOO_LARGE', 'oversized error_category rejected before token resolution');
select throws_ok($$select public.connect_record_delivery_v1(repeat('t', 40), 'idem-0001-key', repeat('r', 129), 'fp', 'failure', 'x')$$, '22023', 'CONNECT_PAYLOAD_TOO_LARGE', 'oversized resource rejected before token resolution');
select throws_ok($$select public.connect_record_delivery_v1(repeat('t', 40), 'idem-0001-key', 'catalogue.products', 'fp', 'failure', repeat('e', 128))$$, 'P0001', 'CONNECT_AUTHORIZATION_DENIED', 'boundary-length category passes the bound and an unknown token is denied');
select throws_ok($$select public.connect_record_delivery_v1('short', 'idem-0001-key', 'catalogue.products', 'fp', 'failure', 'x')$$, 'P0001', 'CONNECT_TOKEN_INVALID', 'short token rejected');

-- ---------------------------------------------------- submit_b2b_access_request_v2
select throws_ok($$select * from public.submit_b2b_access_request_v2(repeat('b', 201), 'Contact', 'hardening@example.test', '9876501234', null, null, null, null, true, true)$$, '22023', 'VALIDATION_FAILED: input exceeds the permitted length', 'oversized business name rejected');
select throws_ok($$select * from public.submit_b2b_access_request_v2('Biz', 'Contact', repeat('e', 250) || '@x.test', '9876501234', null, null, null, null, true, true)$$, '22023', 'VALIDATION_FAILED: input exceeds the permitted length', 'oversized email rejected');
select lives_ok($$select * from public.submit_b2b_access_request_v2('Hardening Biz', 'Contact', 'hardening-v1@example.test', '9876501234', null, null, null, null, true, true)$$, 'valid registration still accepted');
select is((select duplicate from public.submit_b2b_access_request_v2('Hardening Biz', 'Contact', 'hardening-v1@example.test', '9876501234', null, null, null, null, true, true)), true, 'replay returns the existing application (duplicate = true)');

select * from finish();
rollback;
