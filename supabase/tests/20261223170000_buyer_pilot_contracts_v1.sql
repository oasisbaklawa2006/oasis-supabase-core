-- Contracts for the Buyer App pilot migrations:
--   20261223170000_buyer_product_prices_v1_min_carton_qty.sql
--   20261223171000_complaint_evidence_storage_v1.sql
--   20261223172000_customer_account_deletion_request_v1.sql
-- All fixtures are synthetic and rolled back.
begin;
select plan(62);

create schema bpc_t;
create function bpc_t.act_as(p_sub text) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', p_sub, 'role', 'authenticated')::text, true),
         set_config('request.jwt.claim.sub', p_sub, true)
$$;
create function bpc_t.mk_order(p_company uuid) returns uuid
language plpgsql as $$
declare
  v_order uuid := gen_random_uuid();
  v_inv uuid := gen_random_uuid();
  v_corr text := 'bpc-' || gen_random_uuid()::text;
begin
  insert into public.orders (id, order_number, order_origin, company_id)
  values (v_order, 'BP-' || substr(v_order::text, 1, 8), 'CUSTOMER_APP', p_company);
  insert into public.final_invoices (
    id, commercial_version_id, company_id, correlation_id, document_reference, finance_dpl_receipt_id, gross_total,
    idempotency_key, invoice_date, invoice_fingerprint, invoice_number, issued_by, issued_role, order_id,
    proforma_invoice_id, reason, status, tax_total, taxable_total
  ) values (
    v_inv, gen_random_uuid(), p_company, v_corr, 'DOC-' || v_corr, gen_random_uuid(), 100,
    'inv-' || v_corr, (now() at time zone 'Asia/Kolkata')::date, repeat('a', 64), 'INV-' || v_corr,
    gen_random_uuid(), 'FINANCE_HEAD', v_order, gen_random_uuid(), 'status fixture', 'ISSUED', 0, 100
  );
  insert into public.dispatch_proof_packets (
    correlation_id, dispatched_at, evidence_references, final_invoice_id, finance_dispatch_clearance_event_id,
    finance_dpl_receipt_id, gate_decision_ids, idempotency_key, order_id, proof_fingerprint, recorded_by,
    recorded_role, transport_snapshot
  ) values (
    v_corr, now(), '[]'::jsonb, v_inv, gen_random_uuid(), gen_random_uuid(), '[]'::jsonb, 'dp-' || v_corr, v_order,
    repeat('b', 64), gen_random_uuid(), 'DISPATCH_HEAD', '{}'::jsonb
  );
  return v_order;
end $$;

-- a: buyer of company A; b: buyer of company B; c: second buyer of A; d: admin; e: unapproved customer; f: other staff
set local session_replication_role = replica;
insert into auth.users (id) select ('00000000-0000-4000-8000-00000000000' || x)::uuid from unnest(array['a','b','c','d','e','f']) x;
insert into public.companies (id, business_name, status, is_frozen) values
  ('00000000-0000-4000-8000-0000000000a1', 'Pilot Co A', 'active', false),
  ('00000000-0000-4000-8000-0000000000b1', 'Pilot Co B', 'active', false);
insert into public.profiles (id, company_id, is_approved, status, role) values
  ('00000000-0000-4000-8000-00000000000a', '00000000-0000-4000-8000-0000000000a1', true, 'approved', 'b2b_buyer'),
  ('00000000-0000-4000-8000-00000000000b', '00000000-0000-4000-8000-0000000000b1', true, 'approved', 'b2b_buyer'),
  ('00000000-0000-4000-8000-00000000000c', '00000000-0000-4000-8000-0000000000a1', true, 'approved', 'b2b_buyer'),
  ('00000000-0000-4000-8000-00000000000e', null, false, 'pending', 'b2b_buyer');
insert into public.users (id, role, is_active) values
  ('00000000-0000-4000-8000-00000000000d', 'ADMIN', true),
  ('00000000-0000-4000-8000-00000000000f', 'DISPATCH_MANAGER', true);
insert into public.products (id, name, product_name, category, sku, hsn_code, is_active, visible_in_catalog, is_catalogue_ready, uom)
  select ('00000000-0000-4000-8000-00000000' || n)::uuid, 'Pilot ' || n, 'Pilot ' || n, 'bulk_sweets', 'PILOT' || n, '1704', true, true, true, 'box'
  from generate_series(2001, 2004) n;
insert into public.product_pricing_rules (product_id, base_price, currency, uom, gst_rate, tax_inclusive, price_channel, approval_status)
  select ('00000000-0000-4000-8000-00000000' || n)::uuid, 100, 'INR', 'box', 5, true, 'b2b', 'approved' from generate_series(2001, 2004) n;
insert into public.product_moq_rules (product_id, channel, moq_applicable, moq_value, increment_value, min_carton_qty, updated_at) values
  ('00000000-0000-4000-8000-000000002001', 'b2b', true, 5, 1, 99, now() - interval '1 day'),
  ('00000000-0000-4000-8000-000000002001', 'b2b', true, 5, 1, 12, now()),
  ('00000000-0000-4000-8000-000000002002', 'b2b', true, 5, 1, null, now()),
  ('00000000-0000-4000-8000-000000002003', 'b2b', false, null, null, 6, now());
select set_config('bpc.order_a', bpc_t.mk_order('00000000-0000-4000-8000-0000000000a1')::text, true);
select set_config('bpc.order_a2', bpc_t.mk_order('00000000-0000-4000-8000-0000000000a1')::text, true);
select set_config('bpc.order_b', bpc_t.mk_order('00000000-0000-4000-8000-0000000000b1')::text, true);
set local session_replication_role = origin;

create function bpc_t.path(p_co text, p_user text, p_order text, p_file text default '11111111-1111-4111-8111-111111111111.jpg')
returns text language sql stable as $$
  select '00000000-0000-4000-8000-0000000000' || p_co || '/00000000-0000-4000-8000-00000000000' || p_user || '/'
    || current_setting('bpc.' || p_order) || '/' || p_file
$$;
create function bpc_t.ref(p_path text) returns jsonb language sql immutable as $$
  select jsonb_build_object('kind', 'storage_object', 'bucket_id', 'complaint-evidence', 'object_path', p_path)
$$;
create function bpc_t.put(p_path text) returns void language sql as $$
  insert into storage.objects (bucket_id, name, owner_id) values ('complaint-evidence', p_path, auth.uid()::text)
$$;
create function bpc_t.file(p_key text, p_order text, p_evidence jsonb) returns uuid language sql as $$
  select complaint_id from public.submit_customer_commercial_complaint_v1(
    p_key, current_setting('bpc.' || p_order)::uuid, 'DAMAGE', 'Boxes arrived crushed', p_evidence)
$$;
grant usage on schema bpc_t to public;
grant execute on all functions in schema bpc_t to public;

-- 1. Carton rule in the price projection ---------------------------------------------------------------------------------
select ok(has_function_privilege('authenticated', 'public.buyer_product_prices_v1()', 'EXECUTE')
  and has_function_privilege('service_role', 'public.buyer_product_prices_v1()', 'EXECUTE')
  and not has_function_privilege('anon', 'public.buyer_product_prices_v1()', 'EXECUTE'), 'recreated price function keeps its grants');
set local role authenticated; select bpc_t.act_as('00000000-0000-4000-8000-00000000000a');
select is((select min_carton_qty from public.buyer_product_prices_v1() where product_id = '00000000-0000-4000-8000-000000002001'), 12::numeric, 'latest B2B carton rule is returned');
select is((select min_carton_qty from public.buyer_product_prices_v1() where product_id = '00000000-0000-4000-8000-000000002002'), null::numeric, 'no carton rule returns NULL');
select is((select min_carton_qty from public.buyer_product_prices_v1() where product_id = '00000000-0000-4000-8000-000000002003'), 6::numeric, 'carton rule is returned even when MOQ is not applicable');
select is((select min_carton_qty from public.buyer_product_prices_v1() where product_id = '00000000-0000-4000-8000-000000002004'), null::numeric, 'a product with no B2B rule returns NULL');
select lives_ok($$select * from public.customer_packaging_offers_v1()$$, 'packaging offers still read the recreated function');
select lives_ok($$select * from public.buyer_packing_profiles_v1()$$, 'packing profiles still read the recreated function');
reset role;
select is((select count(*)::int
           from (select ('00000000-0000-4000-8000-00000000' || n)::uuid id from generate_series(2001, 2004) n) p
           cross join lateral public.customer_resolve_buyer_product_authority_v1('00000000-0000-4000-8000-0000000000a1', p.id) a
           join public.buyer_product_prices_v1() b on b.product_id = p.id
           where b.min_carton_qty is not distinct from a.min_carton_qty), 4, 'the projected rule equals the enforced rule for every product');

-- 2. Complaint evidence bucket and policies --------------------------------------------------------------------------------
select ok((select not public and file_size_limit = 10485760 from storage.buckets where id = 'complaint-evidence'), 'evidence bucket is private and limited to 10 MB');
select ok((select not public_delivery and classification = 'private_customer_document' from public.storage_bucket_contracts where bucket_id = 'complaint-evidence'), 'evidence bucket is registered as private');
select ok(not has_function_privilege('anon', 'public.customer_complaint_evidence_uploadable_v1(text)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'public.verify_complaint_evidence_references_v1()', 'EXECUTE'), 'helpers are not exposed beyond what the policies need');

set local role authenticated; select bpc_t.act_as('00000000-0000-4000-8000-00000000000a');
select lives_ok($$select bpc_t.put(bpc_t.path('a1', 'a', 'order_a'))$$, 'buyer uploads evidence for an own-company order');
select throws_ok($$select bpc_t.put(bpc_t.path('b1', 'a', 'order_b'))$$, '42501', null, 'another company folder is refused');
select throws_ok($$select bpc_t.put(bpc_t.path('a1', 'a', 'order_b'))$$, '42501', null, 'another company order is refused');
select throws_ok($$select bpc_t.put(bpc_t.path('a1', 'c', 'order_a'))$$, '42501', null, 'a colleague folder is refused');
select throws_ok($$select bpc_t.put(bpc_t.path('a1', 'a', 'order_a', 'photo.jpg'))$$, '42501', null, 'a free-form file name is refused');
select throws_ok($$select bpc_t.put(bpc_t.path('a1', 'a', 'order_a', '11111111-1111-4111-8111-111111111112.svg'))$$, '42501', null, 'an unlisted file type is refused');
select throws_ok($$select bpc_t.put(bpc_t.path('a1', 'a', 'order_a', 'x/11111111-1111-4111-8111-111111111112.jpg'))$$, '42501', null, 'a deeper path is refused');
select throws_ok($$insert into storage.objects (bucket_id, name, owner_id) values ('complaint-evidence', bpc_t.path('a1', 'a', 'order_a', '11111111-1111-4111-8111-111111111112.jpg'), '00000000-0000-4000-8000-00000000000b')$$, '42501', null, 'another owner id is refused');
-- Storage blocks direct SQL deletes outright; allow them here so that the access policy itself is what is tested.
select set_config('storage.allow_delete_query', 'true', true);
update storage.objects set name = name || '.x' where bucket_id = 'complaint-evidence';
delete from storage.objects where bucket_id = 'complaint-evidence';
select is((select count(*)::int from storage.objects where bucket_id = 'complaint-evidence' and name = bpc_t.path('a1', 'a', 'order_a')), 1, 'the uploader cannot change or delete evidence');

select bpc_t.act_as('00000000-0000-4000-8000-00000000000c');
select is((select count(*)::int from storage.objects where bucket_id = 'complaint-evidence'), 1, 'a colleague in the same company can read it');
select bpc_t.act_as('00000000-0000-4000-8000-00000000000b');
select is((select count(*)::int from storage.objects where bucket_id = 'complaint-evidence'), 0, 'another company cannot read it');
select lives_ok($$select bpc_t.put(bpc_t.path('b1', 'b', 'order_b'))$$, 'company B uploads its own evidence');
select bpc_t.act_as('00000000-0000-4000-8000-00000000000e');
select is((select count(*)::int from storage.objects where bucket_id = 'complaint-evidence'), 0, 'an unapproved customer cannot read evidence');
select throws_ok($$select bpc_t.put(bpc_t.path('a1', 'e', 'order_a'))$$, '42501', null, 'an unapproved customer cannot upload');
select bpc_t.act_as('00000000-0000-4000-8000-00000000000f');
select is((select count(*)::int from storage.objects where bucket_id = 'complaint-evidence'), 2, 'internal staff can read all evidence');
reset role;
set local role anon; select set_config('request.jwt.claims', '', true), set_config('request.jwt.claim.sub', '', true);
select is((select count(*)::int from storage.objects where bucket_id = 'complaint-evidence'), 0, 'anonymous callers read nothing');
reset role;

-- 3. Reference verification when a complaint is filed ------------------------------------------------------------------------
set local role authenticated; select bpc_t.act_as('00000000-0000-4000-8000-00000000000a');
select throws_ok($$select bpc_t.file('k1', 'order_a', jsonb_build_array(bpc_t.ref(bpc_t.path('a1', 'a', 'order_a', '22222222-2222-4222-8222-222222222222.jpg'))))$$, '22023', 'COMPLAINT_EVIDENCE_FILE_INVALID', 'a file that was never uploaded is rejected');
select throws_ok($$select bpc_t.file('k1', 'order_a', jsonb_build_array(bpc_t.ref(bpc_t.path('b1', 'b', 'order_b'))))$$, '22023', 'COMPLAINT_EVIDENCE_FILE_INVALID', 'another company file is rejected');
select throws_ok($$select bpc_t.file('k1', 'order_a2', jsonb_build_array(bpc_t.ref(bpc_t.path('a1', 'a', 'order_a'))))$$, '22023', 'COMPLAINT_EVIDENCE_FILE_INVALID', 'a file of a different order is rejected');
select throws_ok($$select bpc_t.file('k1', 'order_a', jsonb_build_array(bpc_t.ref(bpc_t.path('a1', 'a', 'order_a')) || '{"url":"https://example.com"}'))$$, '22023', 'COMPLAINT_EVIDENCE_FILE_INVALID', 'extra keys on a file reference are rejected');
select throws_ok($$select bpc_t.file('k1', 'order_a', jsonb_build_array('complaint-evidence/' || bpc_t.path('a1', 'a', 'order_a')))$$, '22023', 'COMPLAINT_EVIDENCE_FILE_INVALID', 'a text pointing at the bucket is rejected');
select throws_ok($$select bpc_t.file('k1', 'order_a', '[{"kind":"storage_object","bucket_id":"receipts","object_path":"x"}]')$$, '22023', 'COMPLAINT_EVIDENCE_FILE_INVALID', 'a file reference to another bucket is rejected');
select throws_ok($$select bpc_t.file('k1', 'order_a', '[{"kind":"storage_object"}]')$$, '22023', 'COMPLAINT_EVIDENCE_FILE_INVALID', 'a file reference with no path is rejected');
select is((select count(*)::int from public.support_tickets where created_by = '00000000-0000-4000-8000-00000000000a'), 0, 'rejected claims leave no ticket behind');
select isnt(bpc_t.file('k1', 'order_a', jsonb_build_array(bpc_t.ref(bpc_t.path('a1', 'a', 'order_a')), 'Seal was broken')), null, 'an uploaded photo with a text note is accepted');
select is(bpc_t.file('k1', 'order_a', jsonb_build_array(bpc_t.ref(bpc_t.path('a1', 'a', 'order_a')), 'Seal was broken')),
          (select id from public.commercial_complaints where order_id = current_setting('bpc.order_a')::uuid), 'a retry returns the same complaint');
select isnt(bpc_t.file('k2', 'order_a2', '["photo sent on WhatsApp"]'), null, 'text-only references from the released app are still accepted');
reset role;

-- The per-order upload limit
insert into storage.objects (bucket_id, name, owner_id)
  select 'complaint-evidence', bpc_t.path('a1', 'a', 'order_a2', gen_random_uuid()::text || '.jpg'), '00000000-0000-4000-8000-00000000000a' from generate_series(1, 40);
set local role authenticated; select bpc_t.act_as('00000000-0000-4000-8000-00000000000a');
select throws_ok($$select bpc_t.put(bpc_t.path('a1', 'a', 'order_a2', '33333333-3333-4333-8333-333333333333.jpg'))$$, '42501', null, 'the 41st file for one order is refused');

-- 4. Account deletion requests -----------------------------------------------------------------------------------------------
select is((select count(*)::int from public.customer_account_deletion_status_v1()), 0, 'no request yet');
select is((select already_requested from public.request_customer_account_deletion_v1('  Closing the shop ')), false, 'a first request is recorded');
select is((select already_requested from public.request_customer_account_deletion_v1()), true, 'asking again returns the open request');
select is((select status from public.customer_account_deletion_status_v1()), 'requested', 'the customer sees the status');
select throws_ok($$select 1 from public.customer_account_deletion_requests$$, '42501', null, 'the customer cannot read the table, only the status RPC');
select throws_ok($$select * from public.list_customer_account_deletion_requests_v1()$$, '42501', 'ACCOUNT_DELETION_ADMIN_REQUIRED', 'the customer cannot read the queue');
select throws_ok($$insert into public.customer_account_deletion_requests (user_id) values (auth.uid())$$, '42501', null, 'the customer cannot write the table');
select throws_ok($$select * from public.decide_customer_account_deletion_v1(gen_random_uuid(), 'completed', 'x')$$, '42501', 'ACCOUNT_DELETION_ADMIN_REQUIRED', 'the customer cannot decide');
select is(public.cancel_customer_account_deletion_v1(), true, 'the customer can cancel');
select is((select already_requested from public.request_customer_account_deletion_v1()), false, 'and can ask again later');
select throws_ok($$select * from public.request_customer_account_deletion_v1(repeat('x', 501))$$, '22023', 'ACCOUNT_DELETION_REASON_TOO_LONG', 'an over-long reason is rejected');
select bpc_t.act_as('00000000-0000-4000-8000-00000000000e');
select is((select already_requested from public.request_customer_account_deletion_v1()), false, 'an unapproved customer can also ask');
select bpc_t.act_as('00000000-0000-4000-8000-00000000000f');
select throws_ok($$select * from public.request_customer_account_deletion_v1()$$, '42501', 'ACCOUNT_DELETION_CUSTOMER_ONLY', 'staff cannot use the customer request');
select throws_ok($$select * from public.list_customer_account_deletion_requests_v1()$$, '42501', 'ACCOUNT_DELETION_ADMIN_REQUIRED', 'non-admin staff cannot read requests');
select bpc_t.act_as('00000000-0000-4000-8000-00000000000d');
select set_config('bpc.req', (select request_id::text from public.list_customer_account_deletion_requests_v1() where user_id = '00000000-0000-4000-8000-00000000000a'), true);
select is((select count(*)::int from public.list_customer_account_deletion_requests_v1()), 2, 'an administrator sees the two open requests');
select is((select count(*)::int from public.list_customer_account_deletion_requests_v1(true)), 3, 'and the cancelled one when asked');
select throws_ok($$select * from public.decide_customer_account_deletion_v1(current_setting('bpc.req')::uuid, 'completed', ' ')$$, '22023', 'ACCOUNT_DELETION_NOTE_REQUIRED', 'closing a request needs a note');
select is((select status from public.decide_customer_account_deletion_v1(current_setting('bpc.req')::uuid, 'in_review')), 'in_review', 'an administrator takes the request');
select bpc_t.act_as('00000000-0000-4000-8000-00000000000a');
select is(public.cancel_customer_account_deletion_v1(), false, 'it cannot be cancelled once under review');
select bpc_t.act_as('00000000-0000-4000-8000-00000000000d');
select is((select status from public.decide_customer_account_deletion_v1(current_setting('bpc.req')::uuid, 'completed', 'Login removed; invoices retained')), 'completed', 'and records the outcome');
select throws_ok($$select * from public.decide_customer_account_deletion_v1(current_setting('bpc.req')::uuid, 'rejected', 'x')$$, '55000', 'ACCOUNT_DELETION_REQUEST_CLOSED', 'a closed request cannot change');
reset role;
select ok(exists (select 1 from auth.users where id = '00000000-0000-4000-8000-00000000000a')
  and exists (select 1 from public.profiles where id = '00000000-0000-4000-8000-00000000000a'), 'recording completion deletes nothing by itself');
delete from public.profiles where id = '00000000-0000-4000-8000-00000000000e';
delete from auth.users where id = '00000000-0000-4000-8000-00000000000e';
select is((select count(*)::int from public.customer_account_deletion_requests where user_id is null), 1, 'the request survives removal of the login');

select * from finish();
rollback;
