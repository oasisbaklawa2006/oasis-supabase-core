-- Contract for migration 20261231130000_easebuzz_payment_result_v1.sql.

begin;
select plan(4);

select ok(has_function_privilege('service_role', 'public.apply_easebuzz_payment_result_v1(uuid,text,text,numeric,jsonb)', 'EXECUTE'),
  'Edge service role can apply a provider result');
select ok(not has_function_privilege('authenticated', 'public.apply_easebuzz_payment_result_v1(uuid,text,text,numeric,jsonb)', 'EXECUTE'),
  'a buyer cannot mark their own order paid');
select ok(not has_function_privilege('anon', 'public.apply_easebuzz_payment_result_v1(uuid,text,text,numeric,jsonb)', 'EXECUTE'),
  'anon cannot apply a provider result');

select lives_ok($test$
DO $gw$
DECLARE
  v_staff uuid := 'eb5e0000-0000-0000-0000-000000000001';
  v_company uuid := 'eb5e0000-0000-0000-0000-000000000010';
  v_order uuid := 'eb5e0000-0000-0000-0000-000000000020';
  v_pi uuid := 'eb5e0000-0000-0000-0000-000000000030';
  v_version uuid := 'eb5e0000-0000-0000-0000-000000000040';
  v_intent uuid := 'eb5e0000-0000-0000-0000-000000000050';
  v_result jsonb;
  v_snapshot jsonb := jsonb_build_object('order_id', 'eb5e0000-0000-0000-0000-000000000020',
    'lines', jsonb_build_array(jsonb_build_object('quantity', 1)));
BEGIN
  set local session_replication_role = replica;
  INSERT INTO auth.users(id, email) VALUES (v_staff, 'easebuzz@test.invalid');
  INSERT INTO public.users(id, role, name, is_active) VALUES (v_staff, 'FINANCE_EXEC', 'Easebuzz Staff', true)
    ON CONFLICT (id) DO UPDATE SET role = EXCLUDED.role, is_active = true;
  INSERT INTO public.companies(id, business_name, status) VALUES (v_company, 'Easebuzz Co', 'active');
  INSERT INTO public.orders(id, company_id, order_number, order_origin, tracking_token, sales_order_value, advance_required, status)
  VALUES (v_order, v_company, 'EB-ORD-1', 'MANUAL', 'eb-ord-1-token', 100000, 30000, 'active');
  INSERT INTO public.sales_order_commercial_versions(
    id, order_id, version_number, source_channel, commercial_snapshot, snapshot_fingerprint,
    sales_order_value, advance_required, change_reason, correlation_id, idempotency_key
  ) VALUES (v_version, v_order, 1, 'TEST', v_snapshot, md5(v_snapshot::text), 100000, 30000, 'fixture', 'corr', 'eb-version-1');
  INSERT INTO public.sales_order_proforma_invoices(
    id, order_id, commercial_version_id, commercial_version_number, frozen_commercial_snapshot,
    frozen_snapshot_fingerprint, status, reason, source, correlation_id, idempotency_key
  ) VALUES (v_pi, v_order, v_version, 1, v_snapshot, md5(v_snapshot::text), 'READY_FOR_ISSUE', 'fixture', 'TEST', 'corr', 'eb-pi-1');
  -- Already past its 30 minute window: a confirmed payment must still settle.
  INSERT INTO public.payment_gateway_payable_intents(
    id, order_id, company_id, proforma_invoice_id, commercial_version_id, payment_purpose, provider_code,
    canonical_amount, currency, status, facts_snapshot, expires_at, correlation_id, idempotency_key,
    created_by, created_role
  ) VALUES (v_intent, v_order, v_company, v_pi, v_version, 'advance', 'generic', 30000, 'INR', 'pending', '{}'::jsonb,
    statement_timestamp() - interval '1 hour', 'corr', 'eb-intent-1', v_staff, 'FINANCE_EXEC');
  set local session_replication_role = default;

  PERFORM set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
  set local role service_role;
  BEGIN
    PERFORM public.apply_easebuzz_payment_result_v1(v_intent, 'payment_success', 'E1', 29999, '{"status":"success"}');
    RAISE EXCEPTION 'EB_AMOUNT_MISMATCH_NOT_REJECTED';
  EXCEPTION WHEN sqlstate '40001' THEN NULL;
  END;
  v_result := public.apply_easebuzz_payment_result_v1(v_intent, 'payment_success', 'E1', 30000, '{"status":"success"}');
  IF v_result->>'outcome' <> 'settled' THEN RAISE EXCEPTION 'EB_NOT_SETTLED %', v_result; END IF;
  -- Browser return and webhook both deliver the same result.
  v_result := public.apply_easebuzz_payment_result_v1(v_intent, 'payment_success', 'E1', 30000, '{"status":"success","mode":"UPI"}');
  IF v_result->>'outcome' <> 'settled' THEN RAISE EXCEPTION 'EB_REPLAY_FAILED %', v_result; END IF;
  reset role;
  IF (SELECT count(*) FROM public.order_payments WHERE order_id = v_order) <> 1 THEN RAISE EXCEPTION 'EB_PAYMENT_COUNT'; END IF;
  IF (SELECT status FROM public.order_payments WHERE order_id = v_order) <> 'uploaded' THEN
    RAISE EXCEPTION 'EB_PAYMENT_SKIPPED_FINANCE';
  END IF;
END;
$gw$;
$test$, 'a late confirmed payment settles once, as uploaded proof for Finance');

select * from finish();
rollback;
