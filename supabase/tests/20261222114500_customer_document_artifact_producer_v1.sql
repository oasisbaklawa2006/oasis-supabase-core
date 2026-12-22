-- Producer v1 path + grant behaviour pins (flat company_id/document_id.pdf objects).
-- Complements 20261220130000_customer_documents_download_grant_contract_v1.sql (#736).
begin;
select plan(7);

select has_index(
  'public',
  'customer_document_artifacts',
  'customer_document_artifacts_document_type_document_id_key',
  'UNIQUE (document_type, document_id) backs idempotent producer registration'
);

select set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
set local session_replication_role = replica;

insert into public.final_invoices (
  id, order_id, company_id, proforma_invoice_id, commercial_version_id, finance_dpl_receipt_id,
  invoice_number, invoice_date, taxable_total, tax_total, gross_total, status, document_reference,
  invoice_fingerprint, issued_by, issued_role, reason, correlation_id, idempotency_key
) values
  (
    'e7700000-0000-4000-8000-0000000000f1',
    gen_random_uuid(),
    'e7700000-0000-4000-8000-0000000000c1',
    gen_random_uuid(),
    gen_random_uuid(),
    gen_random_uuid(),
    'PROD-INV-1',
    current_date,
    100,
    18,
    118,
    'ISSUED',
    'opaque://prod-ref',
    repeat('c', 64),
    gen_random_uuid(),
    'FINANCE_EXEC',
    'producer_v1_fixture',
    'prod-v1-1',
    'prod-v1-key-1'
  ),
  (
    'e7700000-0000-4000-8000-0000000000f2',
    gen_random_uuid(),
    'e7700000-0000-4000-8000-0000000000c1',
    gen_random_uuid(),
    gen_random_uuid(),
    gen_random_uuid(),
    'PROD-INV-2',
    current_date,
    100,
    18,
    118,
    'VOIDED_BY_COMPENSATING_DOCUMENT',
    'opaque://prod-ref-2',
    repeat('d', 64),
    gen_random_uuid(),
    'FINANCE_EXEC',
    'producer_v1_fixture',
    'prod-v1-2',
    'prod-v1-key-2'
  );

insert into public.customer_document_artifacts (
  document_type, document_id, company_id, bucket_id, object_path
) values (
  'FINAL_INVOICE',
  'e7700000-0000-4000-8000-0000000000f1',
  'e7700000-0000-4000-8000-0000000000c1',
  'final-invoices',
  'e7700000-0000-4000-8000-0000000000c1/e7700000-0000-4000-8000-0000000000f1.pdf'
);

select throws_ok(
  $$insert into public.customer_document_artifacts (document_type, document_id, company_id, bucket_id, object_path)
    values (
      'FINAL_INVOICE',
      'e7700000-0000-4000-8000-0000000000f1',
      'e7700000-0000-4000-8000-0000000000c1',
      'final-invoices',
      'e7700000-0000-4000-8000-0000000000c1/e7700000-0000-4000-8000-0000000000f1.pdf'
    )$$,
  '23505',
  null,
  'duplicate (document_type, document_id) is rejected for producer idempotency'
);

insert into public.customer_document_artifacts (
  document_type, document_id, company_id, bucket_id, object_path
) values (
  'FINAL_INVOICE',
  'e7700000-0000-4000-8000-0000000000f2',
  'e7700000-0000-4000-8000-0000000000c1',
  'final-invoices',
  'e7700000-0000-4000-8000-0000000000c1/e7700000-0000-4000-8000-0000000000f2.pdf'
);

set local session_replication_role = origin;

select is(
  public.customer_document_download_grant_url_v1(
    'e7700000-0000-4000-8000-0000000000c1',
    'FINAL_INVOICE',
    'e7700000-0000-4000-8000-0000000000f1'
  ),
  '/storage/v1/object/authenticated/final-invoices/e7700000-0000-4000-8000-0000000000c1/e7700000-0000-4000-8000-0000000000f1.pdf',
  'ISSUED doc with producer-flat path yields non-NULL download_grant_url route'
);

select isnt(
  public.customer_document_download_grant_url_v1(
    'e7700000-0000-4000-8000-0000000000c1',
    'FINAL_INVOICE',
    'e7700000-0000-4000-8000-0000000000f1'
  ),
  null,
  'ISSUED grant URL is present (non-NULL)'
);

select is(
  public.customer_document_download_grant_url_v1(
    'e7700000-0000-4000-8000-0000000000c1',
    'FINAL_INVOICE',
    'e7700000-0000-4000-8000-0000000000f2'
  ),
  null,
  'VOIDED doc yields NULL download_grant_url even with artifact row'
);

select is(
  public.customer_document_download_grant_url_v1(
    'e7700000-0000-4000-8000-0000000000c2',
    'FINAL_INVOICE',
    'e7700000-0000-4000-8000-0000000000f1'
  ),
  null,
  'foreign buyer company yields NULL download_grant_url'
);

select * from finish();
rollback;