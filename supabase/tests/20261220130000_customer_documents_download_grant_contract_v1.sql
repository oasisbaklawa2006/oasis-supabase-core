-- Contract coverage for 20261220130000_customer_documents_download_grant_contract_v1.
begin;
select plan(24);

select has_function('public', 'customer_documents_v1', array[]::text[], 'customer_documents_v1 exists');
select ok(lower(pg_get_function_result('public.customer_documents_v1()'::regprocedure)) like '%availability_state text, download_grant_url text)', 'download_grant_url is appended after the existing ten columns');
select ok(lower(pg_get_function_result('public.customer_documents_v1()'::regprocedure)) like '%document_type text, document_id uuid, document_number text%', 'existing columns keep their names and order');
select ok(has_function_privilege('authenticated', 'public.customer_documents_v1()', 'EXECUTE')
  and not has_function_privilege('anon', 'public.customer_documents_v1()', 'EXECUTE')
  and not has_function_privilege('service_role', 'public.customer_documents_v1()', 'EXECUTE')
  and not has_function_privilege('public', 'public.customer_documents_v1()', 'EXECUTE'), 'documents stay authenticated-only');
select ok(not has_function_privilege('authenticated', 'public.customer_document_download_grant_url_v1(uuid,text,uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.customer_document_download_grant_url_v1(uuid,text,uuid)', 'EXECUTE')
  and not has_function_privilege('service_role', 'public.customer_document_download_grant_url_v1(uuid,text,uuid)', 'EXECUTE')
  and not has_function_privilege('public', 'public.customer_document_download_grant_url_v1(uuid,text,uuid)', 'EXECUTE'), 'the grant helper is not callable by any client role');
select ok(pg_get_functiondef('public.customer_documents_v1()'::regprocedure) not like '%document_reference%'
  and pg_get_functiondef('public.customer_documents_v1()'::regprocedure) not like '%proof_url%'
  and pg_get_functiondef('public.customer_documents_v1()'::regprocedure) not like '%storage%'
  and pg_get_functiondef('public.customer_documents_v1()'::regprocedure) like '%customer_buyer_eligible_company_id%', 'the document contract body still has no document_reference/proof_url/storage and stays company-scoped');
select ok(not has_table_privilege('anon', 'public.customer_document_artifacts', 'SELECT')
  and not has_table_privilege('authenticated', 'public.customer_document_artifacts', 'SELECT')
  and not has_table_privilege('authenticated', 'public.customer_document_artifacts', 'INSERT')
  and has_table_privilege('service_role', 'public.customer_document_artifacts', 'INSERT')
  and not has_table_privilege('service_role', 'public.customer_document_artifacts', 'UPDATE')
  and not has_table_privilege('service_role', 'public.customer_document_artifacts', 'DELETE'), 'artifact rows are written append-only by service_role only; clients have no table grants');
select ok(exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'customer_document_read_owner_v1' and cmd = 'SELECT' and roles::text = '{authenticated}'
  and qual like '%customer_document_object_readable_v1%'), 'owner-scoped storage SELECT policy exists for authenticated and delegates to the definer predicate');
select ok(has_function_privilege('authenticated', 'public.customer_document_object_readable_v1(text,text)', 'EXECUTE') and not has_function_privilege('anon', 'public.customer_document_object_readable_v1(text,text)', 'EXECUTE') and not has_function_privilege('public', 'public.customer_document_object_readable_v1(text,text)', 'EXECUTE'), 'the storage predicate is executable by authenticated only');
select ok((select p.prosecdef from pg_proc p where p.oid = 'public.customer_document_object_readable_v1(text,text)'::regprocedure), 'the storage predicate is SECURITY DEFINER so policy evaluation needs no table grant');
select throws_ok($$insert into public.customer_document_artifacts (document_type, document_id, company_id, bucket_id, object_path) values ('FINAL_INVOICE', gen_random_uuid(), gen_random_uuid(), 'product-media', 'x/y.pdf')$$, '23514', null, 'only the private document buckets are allowed');
select throws_ok($$insert into public.customer_document_artifacts (document_type, document_id, company_id, bucket_id, object_path) values ('FINAL_INVOICE', gen_random_uuid(), gen_random_uuid(), 'final-invoices', '../escape.pdf')$$, '23514', null, 'path traversal in object_path is rejected');

select set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
set local session_replication_role = replica;
insert into public.final_invoices (id, order_id, company_id, proforma_invoice_id, commercial_version_id, finance_dpl_receipt_id, invoice_number, invoice_date, taxable_total, tax_total, gross_total, status, document_reference, invoice_fingerprint, issued_by, issued_role, reason, correlation_id, idempotency_key) values
  ('d7700000-0000-4000-8000-0000000000f1', gen_random_uuid(), 'd7700000-0000-4000-8000-0000000000c1', gen_random_uuid(), gen_random_uuid(), gen_random_uuid(), 'DG-INV-1', current_date, 100, 18, 118, 'ISSUED', 'opaque://finance-ref', repeat('a', 64), gen_random_uuid(), 'FINANCE_EXEC', 'fixture', 'dg-1', 'dg-key-1'),
  ('d7700000-0000-4000-8000-0000000000f2', gen_random_uuid(), 'd7700000-0000-4000-8000-0000000000c1', gen_random_uuid(), gen_random_uuid(), gen_random_uuid(), 'DG-INV-2', current_date, 100, 18, 118, 'VOIDED_BY_COMPENSATING_DOCUMENT', 'opaque://finance-ref-2', repeat('b', 64), gen_random_uuid(), 'FINANCE_EXEC', 'fixture', 'dg-2', 'dg-key-2');
insert into public.customer_document_artifacts (document_type, document_id, company_id, bucket_id, object_path) values
  ('FINAL_INVOICE', 'd7700000-0000-4000-8000-0000000000f1', 'd7700000-0000-4000-8000-0000000000c1', 'final-invoices', 'd7700000-0000-4000-8000-0000000000c1/DG-INV-1.pdf'),
  ('FINAL_INVOICE', 'd7700000-0000-4000-8000-0000000000f2', 'd7700000-0000-4000-8000-0000000000c1', 'final-invoices', 'd7700000-0000-4000-8000-0000000000c1/DG-INV-2.pdf');
set local session_replication_role = origin;

select is(public.customer_document_download_grant_url_v1('d7700000-0000-4000-8000-0000000000c1', 'FINAL_INVOICE', 'd7700000-0000-4000-8000-0000000000f1'),
  '/storage/v1/object/authenticated/final-invoices/d7700000-0000-4000-8000-0000000000c1/DG-INV-1.pdf', 'an issued, owned final invoice with an artifact yields the authenticated storage route');
select is(public.customer_document_download_grant_url_v1('d7700000-0000-4000-8000-0000000000c1', 'FINAL_INVOICE', 'd7700000-0000-4000-8000-0000000000f2'), null, 'a voided invoice yields no grant even though an artifact row exists');
select is(public.customer_document_download_grant_url_v1('d7700000-0000-4000-8000-0000000000c2', 'FINAL_INVOICE', 'd7700000-0000-4000-8000-0000000000f1'), null, 'another company never receives the grant');
select is(public.customer_document_download_grant_url_v1('d7700000-0000-4000-8000-0000000000c1', 'FINAL_INVOICE', gen_random_uuid()), null, 'a document without an artifact yields NULL');
select is(public.customer_document_object_readable_v1('product-media', 'anything.jpg'), false, 'the predicate is false for buckets outside the private document buckets');
select is(public.customer_document_download_grant_url_v1(null, 'FINAL_INVOICE', 'd7700000-0000-4000-8000-0000000000f1'), null, 'a missing company id fails closed');
select is(public.customer_document_download_grant_url_v1('d7700000-0000-4000-8000-0000000000c1', 'UNKNOWN', 'd7700000-0000-4000-8000-0000000000f1'), null, 'an unknown document type fails closed');

-- Buyer-scoped Storage authorization: run the real storage.objects policy as two authenticated buyers.
set local session_replication_role = replica;
insert into public.companies (id, business_name, status) values
  ('d7700000-0000-4000-8000-0000000000c1', 'DG Co 1', 'active'),
  ('d7700000-0000-4000-8000-0000000000c2', 'DG Co 2', 'active')
  on conflict (id) do nothing;
insert into auth.users (id, email) values
  ('d7700000-0000-4000-8000-0000000000b1', 'dg-b1@example.invalid'),
  ('d7700000-0000-4000-8000-0000000000b2', 'dg-b2@example.invalid');
insert into public.profiles (id, company_id, role, is_approved, status, email) values
  ('d7700000-0000-4000-8000-0000000000b1', 'd7700000-0000-4000-8000-0000000000c1', 'b2b_buyer', true, 'approved', 'dg-b1@example.invalid'),
  ('d7700000-0000-4000-8000-0000000000b2', 'd7700000-0000-4000-8000-0000000000c2', 'b2b_buyer', true, 'approved', 'dg-b2@example.invalid');
insert into storage.objects (bucket_id, name) values
  ('final-invoices', 'd7700000-0000-4000-8000-0000000000c1/DG-INV-1.pdf'),
  ('final-invoices', 'd7700000-0000-4000-8000-0000000000c1/DG-INV-2.pdf');
set local session_replication_role = origin;

select set_config('request.jwt.claims', json_build_object('sub', 'd7700000-0000-4000-8000-0000000000b1', 'role', 'authenticated')::text, true);
set local role authenticated;
select is((select count(*) from storage.objects where bucket_id = 'final-invoices' and name = 'd7700000-0000-4000-8000-0000000000c1/DG-INV-1.pdf'), 1::bigint, 'the owning buyer reads an issued artifact through the storage policy');
select is((select count(*) from storage.objects where bucket_id = 'final-invoices' and name = 'd7700000-0000-4000-8000-0000000000c1/DG-INV-2.pdf'), 0::bigint, 'the owning buyer cannot read a voided artifact');
select set_config('request.jwt.claims', json_build_object('sub', 'd7700000-0000-4000-8000-0000000000b2', 'role', 'authenticated')::text, true);
select is((select count(*) from storage.objects where bucket_id = 'final-invoices' and name = 'd7700000-0000-4000-8000-0000000000c1/DG-INV-1.pdf'), 0::bigint, 'a buyer from another company cannot read the issued artifact');
select is(public.customer_document_object_readable_v1('final-invoices', 'd7700000-0000-4000-8000-0000000000c1/DG-INV-1.pdf'), false, 'the predicate resolves the caller company and denies the other buyer');
select set_config('request.jwt.claims', json_build_object('role', 'authenticated')::text, true);
select is((select count(*) from storage.objects where bucket_id = 'final-invoices' and name like 'd7700000-0000-4000-8000-0000000000c1/%'), 0::bigint, 'an authenticated caller with no buyer identity reads nothing');
reset role;

select * from finish();
rollback;
