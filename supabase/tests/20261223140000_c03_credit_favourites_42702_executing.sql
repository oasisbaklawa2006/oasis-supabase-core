-- Executing regression for C-03 T10/T11 ambiguous-column fixes.
-- Migration 20261223140000_c03_credit_favourites_42702_v1

begin;
select plan(1);

select lives_ok($c03_exec$
do $t$
declare
  v_actor uuid := 'c0300000-0000-4000-8000-000000000001';
  v_company uuid := 'c0300000-0000-4000-8000-000000000010';
  v_order uuid := 'c0300000-0000-4000-8000-000000000020';
  v_version uuid := 'c0300000-0000-4000-8000-000000000030';
  v_pi uuid := 'c0300000-0000-4000-8000-000000000040';
  v_payment uuid := 'c0300000-0000-4000-8000-000000000050';
  v_prior uuid := 'c0300000-0000-4000-8000-000000000060';
  v_buyer uuid := 'c0300000-0000-4000-8000-0000000000b1';
  v_fav_company uuid := 'c0300000-0000-4000-8000-0000000000c1';
  v_product uuid := 'c0300000-0000-4000-8000-000000000051';
  v_other_product uuid := 'c0300000-0000-4000-8000-000000000052';
  v_target_rows int;
  v_other_rows int;
  v_snapshot jsonb;
  v_snapshot_fp text;
  v_request_id uuid;
  v_status text;
  v_already boolean;
  v_out_product uuid;
  v_out_fav boolean;
begin
  v_snapshot := jsonb_build_object('sales_order_value', 100000, 'order_id', v_order::text);
  v_snapshot_fp := md5(v_snapshot::text);
  set local session_replication_role = replica;

  insert into auth.users(id, email) values (v_actor, 'c03-credit@test.invalid') on conflict (id) do nothing;
  insert into public.users(id, role, name, is_active)
  values (v_actor, 'FINANCE_EXEC', 'C03 credit fixture', true)
  on conflict (id) do update set role = excluded.role, is_active = true;
  insert into public.companies(id, business_name, status)
  values (v_company, 'C03 Credit Co', 'active') on conflict (id) do nothing;
  insert into public.orders(id, company_id, order_number, order_origin, tracking_token, sales_order_value, advance_required, status, commercial_current_version)
  values (v_order, v_company, 'C03-ORD-1', 'MANUAL', 'c03-ord-token', 100000, 0, 'active', 1)
  on conflict (id) do nothing;
  insert into public.sales_order_commercial_versions(
    id, order_id, version_number, source_channel, commercial_snapshot, snapshot_fingerprint,
    sales_order_value, advance_required, change_reason, correlation_id, idempotency_key
  ) values (
    v_version, v_order, 1, 'TEST', v_snapshot, v_snapshot_fp,
    100000, 0, 'c03 fixture', 'corr', 'c03-version-1'
  ) on conflict (id) do nothing;
  insert into public.sales_order_proforma_invoices(
    id, order_id, commercial_version_id, commercial_version_number, frozen_commercial_snapshot,
    frozen_snapshot_fingerprint, status, reason, source, correlation_id, idempotency_key
  ) values (
    v_pi, v_order, v_version, 1, v_snapshot, v_snapshot_fp, 'READY_FOR_ISSUE',
    'c03 fixture', 'TEST', 'corr', 'c03-pi-1'
  ) on conflict (id) do nothing;
  insert into public.order_payments(
    id, order_id, company_id, proforma_invoice_id, commercial_version_id,
    payment_type, amount, verified_amount, reference_no, created_by, status, currency
  ) values (
    v_payment, v_order, v_company, v_pi, v_version,
    'advance', 40000, 40000, 'UTR-C03-1', v_actor, 'verified', 'INR'
  ) on conflict (id) do nothing;
  insert into public.credit_requests(
    id, company_id, requested_by, credit_type, requested_amount, status, notes,
    order_id, proforma_invoice_id, commercial_version_id, source_channel, source_reference
  ) values (
    v_prior, v_company, v_actor, 'short_term_so', 10000, 'pending', 'prior source ref',
    v_order, v_pi, v_version, 'WA', 'c03-src-ref-1'
  ) on conflict (id) do nothing;

  insert into public.companies(id, business_name, status)
  values (v_fav_company, 'C03 Favourite Co', 'active') on conflict (id) do nothing;
  insert into auth.users(id, email) values (v_buyer, 'c03-fav@test.invalid') on conflict (id) do nothing;
  insert into public.users(id, email, role, is_active)
  values (v_buyer, 'c03-fav@test.invalid', 'B2B_BUYER', true) on conflict (id) do nothing;
  insert into public.profiles(id, company_id, role, is_approved, status, email)
  values (v_buyer, v_fav_company, 'B2B_BUYER', true, 'approved', 'c03-fav@test.invalid') on conflict (id) do nothing;
  insert into public.products(
    id, sku, product_name, name, category, hsn_code, is_active, visible_in_catalog, is_catalogue_ready,
    moq_value, increment_value, base_price, price_b2b
  ) values (
    v_product, 'C03-SKU', 'C03 Product', 'C03 Product', 'Bakery', '19059090', true, true, true, 1, 1, 100, 100
  ) on conflict (id) do nothing;
  insert into public.product_pricing_rules(product_id, price_channel, approval_status, base_price, calculated_price, currency, uom, gst_rate, tax_inclusive)
  values (v_product, 'b2b', 'approved', 100, 100, 'INR', 'kg', 5, false) on conflict do nothing;
  insert into public.product_moq_rules(product_id, channel, moq_applicable, moq_value, increment_value, min_carton_qty)
  values (v_product, 'b2b', true, 1, 1, 1) on conflict do nothing;
  insert into public.products(
    id, sku, product_name, name, category, hsn_code, is_active, visible_in_catalog, is_catalogue_ready,
    moq_value, increment_value, base_price, price_b2b
  ) values (
    v_other_product, 'C03-SKU-2', 'C03 Product 2', 'C03 Product 2', 'Bakery', '19059090', true, true, true, 1, 1, 100, 100
  ) on conflict (id) do nothing;
  insert into public.product_pricing_rules(product_id, price_channel, approval_status, base_price, calculated_price, currency, uom, gst_rate, tax_inclusive)
  values (v_other_product, 'b2b', 'approved', 100, 100, 'INR', 'kg', 5, false) on conflict do nothing;
  insert into public.product_moq_rules(product_id, channel, moq_applicable, moq_value, increment_value, min_carton_qty)
  values (v_other_product, 'b2b', true, 1, 1, 1) on conflict do nothing;

  set local session_replication_role = default;

  perform set_config('request.jwt.claims', json_build_object('sub', v_actor::text, 'role', 'authenticated', 'aal', 'aal2')::text, true);
  set local role authenticated;

  select r.request_id, r.status, r.already_requested
    into v_request_id, v_status, v_already
  from public.request_credit_authority_v1(
    v_company, v_order, v_pi, v_version,
    'short_term_so', 50000, 'FINANCE', null, 'c03 short term', 'corr-c03-st', 'c03-st-key-1', null, v_actor
  ) r;
  if v_request_id is null or v_status <> 'pending' or v_already then
    raise exception 'C03_SHORT_TERM_REQUEST_FAILED';
  end if;

  select r.request_id, r.status, r.already_requested
    into v_request_id, v_status, v_already
  from public.request_credit_authority_v1(
    v_company, v_order, v_pi, v_version,
    'short_term_so', 10000, 'WA', 'c03-src-ref-1', 'source ref replay', 'corr-c03-sr', 'c03-sr-key-1', null, v_actor
  ) r;
  if v_request_id is distinct from v_prior or v_already is distinct from true then
    raise exception 'C03_SOURCE_REFERENCE_REPLAY_FAILED';
  end if;

  perform set_config('request.jwt.claims', json_build_object('sub', v_buyer::text, 'role', 'authenticated')::text, true);

  perform 1 from public.set_customer_product_favourite_v1(v_other_product, true);

  select f.product_id, f.is_favourite into v_out_product, v_out_fav
  from public.set_customer_product_favourite_v1(v_product, true) f;
  if v_out_product is distinct from v_product or v_out_fav is distinct from true then
    raise exception 'C03_FAVOURITE_SET_FAILED';
  end if;
  -- The table is private to buyers: read the stored rows as the session role.
  reset role;
  select count(*) filter (where cpf.product_id = v_product)::int,
         count(*) filter (where cpf.product_id = v_other_product)::int
    into v_target_rows, v_other_rows
  from public.customer_product_favourites cpf
  where cpf.company_id = v_fav_company and cpf.user_id = v_buyer
    and cpf.product_id in (v_product, v_other_product);
  set local role authenticated;
  if v_target_rows <> 1 or v_other_rows <> 1 then
    raise exception 'C03_FAVOURITE_SET_ROW_STATE_FAILED target=% other=%', v_target_rows, v_other_rows;
  end if;

  select f.product_id, f.is_favourite into v_out_product, v_out_fav
  from public.set_customer_product_favourite_v1(v_product, false) f;
  if v_out_product is distinct from v_product or v_out_fav is distinct from false then
    raise exception 'C03_FAVOURITE_UNSET_FAILED';
  end if;
  -- The table is private to buyers: read the stored rows as the session role.
  reset role;
  select count(*) filter (where cpf.product_id = v_product)::int,
         count(*) filter (where cpf.product_id = v_other_product)::int
    into v_target_rows, v_other_rows
  from public.customer_product_favourites cpf
  where cpf.company_id = v_fav_company and cpf.user_id = v_buyer
    and cpf.product_id in (v_product, v_other_product);
  set local role authenticated;
  if v_target_rows <> 0 or v_other_rows <> 1 then
    raise exception 'C03_FAVOURITE_UNSET_ROW_STATE_FAILED target=% other=%', v_target_rows, v_other_rows;
  end if;

  select f.product_id, f.is_favourite into v_out_product, v_out_fav
  from public.set_customer_product_favourite_v1(v_product, true) f;
  select f.product_id, f.is_favourite into v_out_product, v_out_fav
  from public.set_customer_product_favourite_v1(v_product, true) f;
  if v_out_product is distinct from v_product or v_out_fav is distinct from true then
    raise exception 'C03_FAVOURITE_IDEMPOTENT_SET_FAILED';
  end if;
  -- The table is private to buyers: read the stored rows as the session role.
  reset role;
  select count(*) filter (where cpf.product_id = v_product)::int,
         count(*) filter (where cpf.product_id = v_other_product)::int
    into v_target_rows, v_other_rows
  from public.customer_product_favourites cpf
  where cpf.company_id = v_fav_company and cpf.user_id = v_buyer
    and cpf.product_id in (v_product, v_other_product);
  set local role authenticated;
  if v_target_rows <> 1 or v_other_rows <> 1 then
    raise exception 'C03_FAVOURITE_IDEMPOTENT_ROW_STATE_FAILED target=% other=%', v_target_rows, v_other_rows;
  end if;
end;
$t$;
$c03_exec$, 'T10/T11 RPCs execute short_term_so, source_reference, favourite set and unset without 42702');

select * from finish();
rollback;