-- Contract coverage for 20261216210000_core_p0_database_hardening_v2.
begin;
select plan(51);

select set_config('request.jwt.claims', json_build_object('role','service_role')::text, true);
set local session_replication_role = replica;
insert into auth.users(id,email) values
  ('a2100000-0000-4000-8000-000000000001','p0v2-user-1@test.invalid'),
  ('a2100000-0000-4000-8000-000000000002','p0v2-user-2@test.invalid'),
  ('a2100000-0000-4000-8000-000000000003','p0v2-user-3@test.invalid'),
  ('a2100000-0000-4000-8000-000000000004','p0v2-user-4@test.invalid'),
  ('a2100000-0000-4000-8000-000000000005','p0v2-user-5@test.invalid'),
  ('a2100000-0000-4000-8000-000000000006','p0v2-user-6@test.invalid')
on conflict (id) do nothing;
insert into public.users(id, role, name, is_active) values
  ('a2100000-0000-4000-8000-000000000001','FINANCE_EXEC','P0v2 Finance Maker',true),
  ('a2100000-0000-4000-8000-000000000002','FINANCE_EXEC','P0v2 Finance Checker',true),
  ('a2100000-0000-4000-8000-000000000003','ADMIN','P0v2 Admin',true),
  ('a2100000-0000-4000-8000-000000000004','ADMIN','P0v2 Inactive Admin',false),
  ('a2100000-0000-4000-8000-000000000005','b2b_buyer','P0v2 Buyer',true),
  ('a2100000-0000-4000-8000-000000000006','ADMIN','P0v2 Admin Two',true)
on conflict (id) do update set role = excluded.role, is_active = excluded.is_active;
insert into public.companies(id, business_name, status) values ('a2100000-0000-4000-8000-0000000000c1','P0v2 Co','active'), ('a2100000-0000-4000-8000-0000000000c2','P0v2 Co Two','active') on conflict (id) do nothing;
insert into public.orders(id, company_id, order_number, order_origin, tracking_token, sales_order_value, advance_required, status) values
  ('a2100000-0000-4000-8000-0000000000a1','a2100000-0000-4000-8000-0000000000c1','P0V2-ORD-1','MANUAL','p0v2-ord-1',100000,30000,'cleared_for_dispatch'),
  ('a2100000-0000-4000-8000-0000000000a2','a2100000-0000-4000-8000-0000000000c1','P0V2-ORD-2','MANUAL','p0v2-ord-2',100000,30000,'cleared_for_dispatch')
on conflict (id) do nothing;
insert into public.final_invoices(id, order_id, company_id, proforma_invoice_id, commercial_version_id, finance_dpl_receipt_id,
  invoice_number, invoice_date, taxable_total, tax_total, gross_total, status, document_reference,
  invoice_fingerprint, issued_by, issued_role, reason, correlation_id, idempotency_key)
values ('a2100000-0000-4000-8000-0000000000f1','a2100000-0000-4000-8000-0000000000a1','a2100000-0000-4000-8000-0000000000c1','a2100000-0000-4000-8000-0000000000e1','a2100000-0000-4000-8000-0000000000e2','a2100000-0000-4000-8000-0000000000e3',
  'P0V2-INV-1', current_date, 84745.76, 15254.24, 100000, 'ISSUED', 'p0v2-invoice-doc',
  'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', 'a2100000-0000-4000-8000-000000000001', 'FINANCE_EXEC', 'pgtap fixture', 'p0v2-invoice', 'p0v2-invoice-key')
on conflict (id) do nothing;
insert into public.products (id, name, category, sku, hsn_code, production_department, is_active) values
  ('a2100000-0000-4000-8000-0000000000b1','P0v2 Product','sweets','P0V2-SKU','2106','fusion_sweets',true) on conflict (id) do nothing;
insert into public.ols_departments(code, name) values ('P0V2','P0v2 Department');
insert into public.wallet_opening_balance_evidence(company_id, opening_balance, opening_balance_known, source, reconciliation_key)
values ('a2100000-0000-4000-8000-0000000000c2', 0, true, 'pgtap', 'p0v2-wallet-two') on conflict (company_id) do nothing;
set local session_replication_role = origin;

-- P0-03
select is((select count(*)::int from pg_policies where schemaname='public' and tablename like 'ols\_%' and policyname='ols_auth_read'), 0, 'permissive ols_auth_read policy is gone from every ols_* table');
select is((select count(*)::int from pg_policies where schemaname='public' and tablename like 'ols\_%' and cmd in ('SELECT','ALL') and qual = 'true'), 0, 'no ols_* table keeps a USING (true) read policy');
select is((select count(*)::int from pg_class c join pg_namespace n on n.oid=c.relnamespace, unnest(array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) p(priv)
  where n.nspname='public' and c.relkind in ('r','p') and c.relname like 'ols\_%' and has_table_privilege('anon', c.oid, p.priv)), 0, 'anon holds no privilege on any ols_* table');
select is((select count(*)::int from pg_class c join pg_namespace n on n.oid=c.relnamespace, unnest(array['INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) p(priv)
  where n.nspname='public' and c.relkind in ('r','p') and c.relname like 'ols\_%' and has_table_privilege('authenticated', c.oid, p.priv)), 0, 'authenticated holds no DML/TRUNCATE/REFERENCES/TRIGGER on any ols_* table');
select ok(has_table_privilege('authenticated','public.ols_departments','SELECT') and has_table_privilege('authenticated','public.ols_settings','SELECT'), 'authenticated keeps SELECT where the staff-only policy applies');
select set_config('request.jwt.claims', json_build_object('role','authenticated','sub','a2100000-0000-4000-8000-000000000005')::text, true);
set local request.jwt.claim.sub = 'a2100000-0000-4000-8000-000000000005';
set local request.jwt.claim.role = 'authenticated';

set local role authenticated;
select is((select count(*)::int from public.ols_departments), 0, 'non-staff buyer reads no ols_* rows');
select throws_ok($$insert into public.ols_departments(code,name) values ('X','X')$$, '42501', null, 'authenticated cannot insert into ols_*');
reset role;
select set_config('request.jwt.claims', json_build_object('role','authenticated','sub','a2100000-0000-4000-8000-000000000003')::text, true);
set local request.jwt.claim.sub = 'a2100000-0000-4000-8000-000000000003';
set local request.jwt.claim.role = 'authenticated';

set local role authenticated;
select cmp_ok((select count(*)::int from public.ols_departments), '>=', 1, 'active internal staff can read ols_* rows');
reset role;
select set_config('request.jwt.claims', json_build_object('role','anon')::text, true);
set local request.jwt.claim.sub = '';
set local request.jwt.claim.role = 'anon';

set local role anon;
select throws_ok($$select count(*) from public.ols_departments$$, '42501', null, 'anon cannot read ols_*');
select throws_ok($$truncate public.ols_departments$$, '42501', null, 'anon cannot TRUNCATE ols_*');
reset role;

-- P0-02
select set_config('request.jwt.claims', json_build_object('role','authenticated','sub','a2100000-0000-4000-8000-000000000001','aal','aal2')::text, true);
set local request.jwt.claim.sub = 'a2100000-0000-4000-8000-000000000001';
set local request.jwt.claim.role = 'authenticated';

select lives_ok($$select * from public.apply_finance_hold_v1('a2100000-0000-4000-8000-0000000000c1'::uuid, null, 'a2100000-0000-4000-8000-0000000000f1'::uuid, 'INVOICE', 500, 'pgtap invoice hold', 'p0v2-ev-1', 'p0v2-corr-inv', 'p0v2-key-inv')$$, 'invoice-scope hold is accepted');
select ok((select count(*) from pg_locks where locktype='advisory' and pid=pg_backend_pid() and ((classid::bigint << 32) | objid::bigint) = hashtextextended('finance-dispatch-eligibility:' || 'a2100000-0000-4000-8000-0000000000a1', 0)) >= 1, 'invoice-scope hold takes the order dispatch-eligibility lock');
select ok((select count(*) from pg_locks where locktype='advisory' and pid=pg_backend_pid() and ((classid::bigint << 32) | objid::bigint) = hashtextextended('finance-dispatch-eligibility-company:' || 'a2100000-0000-4000-8000-0000000000c1', 0)) >= 1, 'invoice-scope hold takes the company dispatch-eligibility lock');
select throws_ok($$select public.assert_no_blocking_finance_hold_v1('a2100000-0000-4000-8000-0000000000a1'::uuid)$$, '55000', 'FINANCE_BLOCKING_HOLD_ACTIVE', 'invoice-scope hold blocks the order');
select throws_ok($$select public.assert_active_dispatch_clearance_v1('a2100000-0000-4000-8000-0000000000a1'::uuid)$$, '55000', 'FINANCE_BLOCKING_HOLD_ACTIVE', 'dispatch clearance is refused while an invoice hold is active');
select lives_ok($$select public.assert_no_blocking_finance_hold_v1('a2100000-0000-4000-8000-0000000000a2'::uuid)$$, 'an order without that invoice is unaffected');
select ok(pg_get_functiondef('public.release_b2b_dispatch_carton_at_gate_v1(uuid,uuid)'::regprocedure) like '%assert_active_dispatch_clearance_v1%', 'gate release re-checks dispatch clearance (and therefore holds)');
select lives_ok($$select * from public.release_finance_hold_v1((select id from public.finance_control_events where idempotency_key='p0v2-key-inv'), 'pgtap release invoice hold', 'p0v2-ev-2', 'p0v2-corr-rel-inv', 'p0v2-key-rel-inv')$$, 'invoice hold can be released');
select lives_ok($$select public.assert_no_blocking_finance_hold_v1('a2100000-0000-4000-8000-0000000000a1'::uuid)$$, 'order is clear once the invoice hold is released');
-- P1-13
select lives_ok($$select * from public.apply_finance_hold_v1('a2100000-0000-4000-8000-0000000000c2'::uuid, null, null, 'COMPANY', 150000, 'pgtap pending hold one', 'p0v2-ev-3', 'p0v2-corr-p1', 'p0v2-key-p1')$$, 'large hold is queued for second approval');
select lives_ok($$select * from public.apply_finance_hold_v1('a2100000-0000-4000-8000-0000000000c2'::uuid, null, null, 'COMPANY', 150000, 'pgtap pending hold two', 'p0v2-ev-4', 'p0v2-corr-p2', 'p0v2-key-p2')$$, 'second large hold is queued');
select set_config('request.jwt.claims', json_build_object('role','authenticated','sub','a2100000-0000-4000-8000-000000000002','aal','aal2')::text, true);
set local request.jwt.claim.sub = 'a2100000-0000-4000-8000-000000000002';
set local request.jwt.claim.role = 'authenticated';

select is((select d.decision from public.decide_finance_second_approval_v1((select id from public.finance_control_events where idempotency_key='p0v2-key-p1'), true, 'pgtap approve one', 'p0v2-ev-5', 'p0v2-corr-d1', 'p0v2-key-d1') d), 'APPROVED', 'checker approves the pending hold');
select is((select d.already_decided from public.decide_finance_second_approval_v1((select id from public.finance_control_events where idempotency_key='p0v2-key-p1'), true, 'pgtap approve one', 'p0v2-ev-5', 'p0v2-corr-d1', 'p0v2-key-d1') d), true, 'lost-response retry of the same decision replays instead of raising');
select throws_ok($$select * from public.decide_finance_second_approval_v1((select id from public.finance_control_events where idempotency_key='p0v2-key-p1'), false, 'pgtap changed mind', 'p0v2-ev-5', 'p0v2-corr-d1', 'p0v2-key-d1')$$, '23505', 'FINANCE_SECOND_APPROVAL_IDEMPOTENCY_CONFLICT', 'same key with a different payload still conflicts');
select throws_ok($$select * from public.decide_finance_second_approval_v1((select id from public.finance_control_events where idempotency_key='p0v2-key-p1'), true, 'pgtap second key', 'p0v2-ev-6', 'p0v2-corr-d1b', 'p0v2-key-d1b')$$, '55000', 'FINANCE_SECOND_APPROVAL_ALREADY_DECIDED', 'a new key on a decided hold still reports already decided');
select set_config('request.jwt.claims', json_build_object('role','authenticated','sub','a2100000-0000-4000-8000-000000000001','aal','aal2')::text, true);
set local request.jwt.claim.sub = 'a2100000-0000-4000-8000-000000000001';
set local request.jwt.claim.role = 'authenticated';

select throws_ok($$select * from public.decide_finance_second_approval_v1((select id from public.finance_control_events where idempotency_key='p0v2-key-p2'), true, 'pgtap self approve', 'p0v2-ev-7', 'p0v2-corr-d2', 'p0v2-key-d2')$$, '42501', 'FINANCE_SECOND_APPROVAL_MAKER_CHECKER', 'maker-checker is still enforced');
select set_config('request.jwt.claims', json_build_object('role','authenticated','sub','a2100000-0000-4000-8000-000000000003')::text, true);
set local request.jwt.claim.sub = 'a2100000-0000-4000-8000-000000000003';
set local request.jwt.claim.role = 'authenticated';

set local role authenticated;
select ok(not exists (select 1 from jsonb_array_elements(public.get_finance_control_projection_v1('a2100000-0000-4000-8000-0000000000c2'::uuid)->'second_approval_queue') q where q->>'control_event_id' = (select id::text from public.finance_control_events where idempotency_key='p0v2-key-p1')), 'decided hold is excluded from the second-approval queue');
select ok( exists (select 1 from jsonb_array_elements(public.get_finance_control_projection_v1('a2100000-0000-4000-8000-0000000000c2'::uuid)->'second_approval_queue') q where q->>'control_event_id' = (select id::text from public.finance_control_events where idempotency_key='p0v2-key-p2')), 'undecided hold stays in the second-approval queue');
reset role;
select set_config('request.jwt.claims', json_build_object('role','authenticated','sub','a2100000-0000-4000-8000-000000000001','aal','aal2')::text, true);
set local request.jwt.claim.sub = 'a2100000-0000-4000-8000-000000000001';
set local request.jwt.claim.role = 'authenticated';

select is((select r.already_released from public.release_finance_hold_v1((select id from public.finance_control_events where control_kind='HOLD' and decision='APPLIED' and prior_event_id=(select id from public.finance_control_events where idempotency_key='p0v2-key-p1')), 'pgtap release approved hold', 'p0v2-ev-8', 'p0v2-corr-r1', 'p0v2-key-r1') r), false, 'release applies the first time');
select is((select r.already_released from public.release_finance_hold_v1((select id from public.finance_control_events where control_kind='HOLD' and decision='APPLIED' and prior_event_id=(select id from public.finance_control_events where idempotency_key='p0v2-key-p1')), 'pgtap release approved hold', 'p0v2-ev-8', 'p0v2-corr-r1', 'p0v2-key-r1') r), true, 'lost-response retry of the same release replays instead of raising');
select throws_ok($$select * from public.release_finance_hold_v1((select id from public.finance_control_events where control_kind='HOLD' and decision='APPLIED' and prior_event_id=(select id from public.finance_control_events where idempotency_key='p0v2-key-p1')), 'pgtap release again', 'p0v2-ev-9', 'p0v2-corr-r2', 'p0v2-key-r2')$$, '55000', 'FINANCE_HOLD_ALREADY_RELEASED', 'a new key on a released hold still reports already released');
-- P0-04
select set_config('request.jwt.claims', json_build_object('role','authenticated','sub','a2100000-0000-4000-8000-000000000004')::text, true);
set local request.jwt.claim.sub = 'a2100000-0000-4000-8000-000000000004';
set local request.jwt.claim.role = 'authenticated';

select throws_ok($$select public.accept_production_job('a2100000-0000-4000-8000-0000000000d1'::uuid, 'b1', 'c1')$$, '42501', 'Not authorised', 'inactive user cannot accept a production job');
select throws_ok($$select public.start_production_job('a2100000-0000-4000-8000-0000000000d1'::uuid, 'c1')$$, '42501', 'Not authorised', 'inactive user cannot start a production job');
select throws_ok($$select public.reserve_rgs_stock('P0V2-R0', null, 'a2100000-0000-4000-8000-0000000000b1'::uuid, 'P0V2-SKU', 1, 'rgs', 'p0v2-corr-inactive', 'normal', 'FINISHED_GOODS', null, null, 'internal', null)$$, '42501', 'Not authorised to reserve RGS stock', 'inactive user cannot reserve RGS stock');
select throws_ok($$select public.create_production_shortage_demand('a2100000-0000-4000-8000-0000000000d2'::uuid, 'ARABIC_SWEETS', 'normal', 'c1')$$, '42501', 'Not authorised to create production shortage demand', 'inactive user cannot create production shortage demand');
select throws_ok($$select public.assert_inventory_store_mutation_access('a2100000-0000-4000-8000-000000000004'::uuid, 'FINISHED_GOODS')$$, '42501', 'Not authorised for store FINISHED_GOODS', 'inactive user is refused by the store-access fallback');
select lives_ok($$select public.assert_inventory_store_mutation_access('a2100000-0000-4000-8000-000000000003'::uuid, 'FINISHED_GOODS')$$, 'active admin still passes the store-access check');
-- P1-15
select set_config('request.jwt.claims', json_build_object('role','authenticated','sub','a2100000-0000-4000-8000-000000000003')::text, true);
set local request.jwt.claim.sub = 'a2100000-0000-4000-8000-000000000003';
set local request.jwt.claim.role = 'authenticated';

select lives_ok($$select * from public.reserve_rgs_stock('P0V2-R1', null, 'a2100000-0000-4000-8000-0000000000b1'::uuid, 'P0V2-SKU', 5, 'rgs', 'p0v2-corr-1', 'normal', 'FINISHED_GOODS', null, null, 'internal', 'ref-a')$$, 'first reservation is created');
select is((select count(*)::int from (select * from public.reserve_rgs_stock('P0V2-R1', null, 'a2100000-0000-4000-8000-0000000000b1'::uuid, 'P0V2-SKU', 5, 'rgs', 'p0v2-corr-1', 'normal', 'FINISHED_GOODS', null, null, 'internal', 'ref-a')) x where x.id = (select id from public.inventory_reservations where correlation_id='p0v2-corr-1')), 1, 'matching replay returns the original reservation');
select is((select count(*)::int from public.inventory_reservations where correlation_id='p0v2-corr-1'), 1, 'replay did not create a second reservation');
select throws_ok($$select * from public.reserve_rgs_stock('P0V2-R1', null, 'a2100000-0000-4000-8000-0000000000b1'::uuid, 'P0V2-SKU', 6, 'rgs', 'p0v2-corr-1', 'normal', 'FINISHED_GOODS', null, null, 'internal', 'ref-a')$$, '23505', 'RESERVATION_CORRELATION_CONFLICT', 'replay with a different quantity conflicts');
select throws_ok($$select * from public.reserve_rgs_stock('P0V2-R1', null, 'a2100000-0000-4000-8000-0000000000b1'::uuid, 'P0V2-SKU', 5, 'rgs', 'p0v2-corr-1', 'normal', 'QUARANTINE', null, null, 'internal', 'ref-a')$$, '23505', 'RESERVATION_CORRELATION_CONFLICT', 'replay with a different location conflicts');
select throws_ok($$select * from public.reserve_rgs_stock('P0V2-R1', null, 'a2100000-0000-4000-8000-0000000000b1'::uuid, 'P0V2-SKU', 5, 'rgs', 'p0v2-corr-1', 'normal', 'FINISHED_GOODS', null, null, 'internal', 'ref-b')$$, '23505', 'RESERVATION_CORRELATION_CONFLICT', 'replay with a different demand reference conflicts');
select set_config('request.jwt.claims', json_build_object('role','authenticated','sub','a2100000-0000-4000-8000-000000000006')::text, true);
set local request.jwt.claim.sub = 'a2100000-0000-4000-8000-000000000006';
set local request.jwt.claim.role = 'authenticated';

select throws_ok($$select * from public.reserve_rgs_stock('P0V2-R1', null, 'a2100000-0000-4000-8000-0000000000b1'::uuid, 'P0V2-SKU', 5, 'rgs', 'p0v2-corr-1', 'normal', 'FINISHED_GOODS', null, null, 'internal', 'ref-a')$$, '23505', 'RESERVATION_CORRELATION_CONFLICT', 'replay by a different actor conflicts');
-- P1-07
select ok(pg_get_functiondef('public.buyer_product_prices_v1()'::regprocedure) like '%Asia/Kolkata%' and pg_get_functiondef('public.buyer_product_prices_v1()'::regprocedure) not ilike '%current_date%', 'buyer_product_prices_v1 validates against the IST date');
select ok(pg_get_functiondef('public.customer_resolve_buyer_product_authority_v1(uuid,uuid)'::regprocedure) like '%Asia/Kolkata%' and pg_get_functiondef('public.customer_resolve_buyer_product_authority_v1(uuid,uuid)'::regprocedure) not ilike '%current_date%', 'customer_resolve_buyer_product_authority_v1 validates against the IST date');
select is((select count(*)::int from regexp_matches(pg_get_functiondef('public.decide_finance_second_approval_v1(uuid,boolean,text,text,text,text,uuid)'::regprocedure), 'FROM public.finance_control_idempotency WHERE idempotency_key', 'g')), 2, 'second approval re-reads the replay key after locking the hold (overlapping retry)');
select is((select count(*)::int from regexp_matches(pg_get_functiondef('public.release_finance_hold_v1(uuid,text,text,text,text,uuid)'::regprocedure), 'FROM public.finance_control_idempotency WHERE idempotency_key', 'g')), 2, 'release re-reads the replay key after the dispatch locks (overlapping retry)');
select ok(pg_get_functiondef('public.buyer_product_prices_v1()'::regprocedure) like '%NOT coalesce(bm.moq_applicable, true) THEN NULL%', 'buyer price list returns NULL MOQ and increment where the B2B rule disables MOQ');
select is(((timestamptz '2026-12-16 19:30:00+00') at time zone 'Asia/Kolkata')::date, date '2026-12-17', 'at 19:30 UTC the IST calendar date has already rolled over');
select is(((timestamptz '2026-12-16 19:30:00+00') at time zone 'UTC')::date, date '2026-12-16', 'while the UTC calendar date has not');

select * from finish();
rollback;