-- Review-only Stage 02 SQL vector checks; run in disposable database after candidate.
-- Policy publication authorization and concurrency require seeded integration tests.
DO $$
BEGIN
  IF public.calculate_company_advance_minor_v1(900000,'general') <> 300000
     OR public.calculate_company_advance_minor_v1(1100000,'general') <> 350000
     OR public.calculate_company_advance_minor_v1(500001,'zero') <> 0
     OR public.calculate_company_advance_minor_v1(500001,'priority') <> 500001
     OR public.calculate_company_advance_minor_v1(10000,'general') <> 50000
     OR public.accepted_order_transfer_expires_at_v1('2026-12-10T10:00:00Z') <> '2026-12-11T10:00:00Z'::timestamptz
  THEN RAISE EXCEPTION 'OA_FIN_PAY_002_STAGE02_VECTOR_FAILED'; END IF;
  BEGIN
    PERFORM public.calculate_company_advance_minor_v1(-1,'general');
    RAISE EXCEPTION 'NEGATIVE_AMOUNT_ACCEPTED';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  BEGIN
    PERFORM public.calculate_company_advance_minor_v1(1000,'invented');
    RAISE EXCEPTION 'UNKNOWN_TIER_ACCEPTED';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
END;
$$;
