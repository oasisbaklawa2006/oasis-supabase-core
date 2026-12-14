-- Read-only Phase A holds verification. Caller must pass three psql boolean variables:
--   flags   : current_user may SELECT public.finance_commercial_policy_rollout and
--             public.finance_credit_exposure_rollout
--   bucket  : current_user may SELECT storage.buckets
--   objects : current_user may SELECT storage.objects
-- An unset or non-boolean variable makes \if fail, so a missing probe fails closed. The restricted
-- catalog-only observer (oasis_drift_watch_ro) cannot read those tables; for them the row-level checks
-- are skipped and reported as restricted_observer_catalog_only in the output, never silently passed.
-- Catalog checks below always run and use only pg_catalog.
BEGIN READ ONLY;
DO $$
DECLARE
  signature text;
  fn regprocedure;
  role_name text;
  tbl text;
BEGIN
  IF current_setting('transaction_read_only') <> 'on' THEN
    RAISE EXCEPTION 'read-only session required';
  END IF;
  -- Rollout tables: present, row level security on, no DML/SELECT grant for anon or authenticated.
  FOREACH tbl IN ARRAY ARRAY['finance_commercial_policy_rollout','finance_credit_exposure_rollout'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
        WHERE n.nspname='public' AND c.relname=tbl AND c.relkind='r' AND c.relrowsecurity) THEN
      RAISE EXCEPTION 'rollout table missing or without row level security: %', tbl;
    END IF;
    FOREACH role_name IN ARRAY ARRAY['anon','authenticated'] LOOP
      IF EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
          WHERE n.nspname='public' AND c.relname=tbl
            AND has_table_privilege(role_name, c.oid, 'SELECT,INSERT,UPDATE,DELETE')) THEN
        RAISE EXCEPTION 'rollout table privilege granted: % to %', tbl, role_name;
      END IF;
    END LOOP;
  END LOOP;
  -- Exactly eighteen held mutator RPCs: no role may execute any of them.
  FOREACH signature IN ARRAY ARRAY[
    'public.submit_company_beneficiary_v1(text,text,text,text,text,text)',
    'public.decide_company_beneficiary_v1(uuid,text,text,text,text)',
    'public.request_wallet_withdrawal_v1(bigint,uuid,text)',
    'public.decide_wallet_withdrawal_v1(uuid,text,text,text,text,text)',
    'public.record_offline_collection_declaration_v1(uuid,uuid,uuid,text,bigint,text,text,timestamptz,text,jsonb,text)',
    'public.post_finance_receipt_v1(uuid,text,bigint,date,text,text,uuid[],text)',
    'public.credit_final_invoice_variance_v1(uuid,text)',
    'public.confirm_offline_custody_v1(uuid,text,text,text)',
    'public.review_offline_cash_v1(uuid,text,text,text,text,text,text,boolean,text)',
    'public.mark_offline_cheque_deposited_v1(uuid,text,text)',
    'public.realize_offline_cheque_v1(uuid,text,date,text,text)',
    'public.dishonour_offline_cheque_v1(uuid,text,text,text)',
    'public.reconcile_dishonour_hold_v1(uuid,text,bigint,date,text,text,text)',
    'public.propose_final_invoice_credit_term_v1(uuid,integer,text,text,text)',
    'public.approve_final_invoice_credit_term_v1(uuid,text,text)',
    'public.set_final_invoice_due_date_v1(uuid,date,text,integer,text,text,text)',
    'public.reserve_credit_exposure_v1(uuid,text,text,text)',
    'public.release_credit_exposure_v1(uuid,text)'
  ] LOOP
    fn := to_regprocedure(signature);
    IF fn IS NULL THEN RAISE EXCEPTION 'missing held RPC: %', signature; END IF;
    IF EXISTS (SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl, acldefault('f',p.proowner))) a
      WHERE p.oid=fn AND a.grantee=0 AND a.privilege_type='EXECUTE') THEN
      RAISE EXCEPTION 'PUBLIC execute granted: %', signature;
    END IF;
    FOREACH role_name IN ARRAY ARRAY['anon','authenticated','service_role'] LOOP
      IF has_function_privilege(role_name,fn,'EXECUTE') THEN
        RAISE EXCEPTION 'held RPC executable: % by %', signature, role_name;
      END IF;
    END LOOP;
  END LOOP;
  -- Commercial publication RPC: intentionally authenticated-only. Its rollout flag (checked below
  -- when readable) is the hold; anon/service_role/PUBLIC stay denied.
  fn := to_regprocedure('public.publish_company_commercial_policy_v1(uuid,bigint,text,boolean,text,text,text)');
  IF fn IS NULL THEN RAISE EXCEPTION 'missing publication RPC'; END IF;
  IF EXISTS (SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl, acldefault('f',p.proowner))) a
    WHERE p.oid=fn AND a.grantee=0 AND a.privilege_type='EXECUTE')
     OR has_function_privilege('anon',fn,'EXECUTE')
     OR has_function_privilege('service_role',fn,'EXECUTE')
     OR NOT has_function_privilege('authenticated',fn,'EXECUTE') THEN
    RAISE EXCEPTION 'commercial publication RPC must be executable by authenticated only';
  END IF;
  IF to_regprocedure('public.published_products_v1()') IS NULL
     OR to_regprocedure('public.buyer_product_prices_v1()') IS NULL
     OR to_regprocedure('public.customer_order_status_v1()') IS NULL
     OR to_regprocedure('public.customer_order_items_v1()') IS NULL
     OR to_regprocedure('public.customer_support_tickets_v1()') IS NULL THEN
    RAISE EXCEPTION 'required customer contract missing';
  END IF;
END $$;
\if :flags
DO $$
BEGIN
  IF (SELECT count(*) FROM public.finance_commercial_policy_rollout) <> 1
     OR NOT EXISTS (SELECT 1 FROM public.finance_commercial_policy_rollout WHERE singleton AND NOT enabled)
     OR (SELECT count(*) FROM public.finance_credit_exposure_rollout) <> 1
     OR NOT EXISTS (SELECT 1 FROM public.finance_credit_exposure_rollout WHERE singleton AND NOT enabled) THEN
    RAISE EXCEPTION 'commercial or credit rollout hold missing';
  END IF;
END $$;
\endif
\if :bucket
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM storage.buckets WHERE id='product-media' AND name='product-media'
    AND public AND file_size_limit=52428800
    AND cardinality(allowed_mime_types)=8
    AND allowed_mime_types @> ARRAY['image/jpeg','image/png','image/webp','image/gif','image/avif','video/mp4','video/webm','application/pdf']::text[]) THEN
    RAISE EXCEPTION 'product-media bucket contract mismatch';
  END IF;
  IF EXISTS (SELECT 1 FROM storage.buckets WHERE id='offline-collection-proofs') THEN
    RAISE EXCEPTION 'offline collection proof bucket must remain absent';
  END IF;
END $$;
\endif
\if :objects
DO $$
BEGIN
  -- Preservation: exactly the 56 original objects pre-date the failed migration run
  -- (2026-12-14T14:05:28Z) and none was modified at or after it. Later additions are allowed.
  IF (SELECT count(*) FROM storage.objects WHERE bucket_id='product-media'
        AND created_at < '2026-12-14T14:05:28Z'::timestamptz) <> 56 THEN
    RAISE EXCEPTION 'original product-media object count is not 56';
  END IF;
  IF (SELECT count(*) FROM storage.objects WHERE bucket_id='product-media'
        AND created_at < '2026-12-14T14:05:28Z'::timestamptz
        AND updated_at >= '2026-12-14T14:05:28Z'::timestamptz) <> 0 THEN
    RAISE EXCEPTION 'an original product-media object was modified during or after the migration run';
  END IF;
END $$;
\endif
-- Output: per-check verification status plus the full inventory when objects were readable.
SELECT jsonb_build_object('rollout_flags', CASE WHEN :'flags'::boolean THEN 'verified' ELSE 'restricted_observer_catalog_only' END,
  'product_media_bucket', CASE WHEN :'bucket'::boolean THEN 'verified' ELSE 'restricted_observer_catalog_only' END,
  'product_media_objects', CASE WHEN :'objects'::boolean THEN 'verified' ELSE 'restricted_observer_catalog_only' END) AS checks \gset
\if :objects
SELECT jsonb_build_object('checks', :'checks'::jsonb, 'inventory', coalesce((SELECT jsonb_agg(jsonb_build_object(
  'id',id::text,'name',name,'metadata',metadata,
  'created_at',to_char(created_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
  'updated_at',to_char(updated_at AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"')) ORDER BY id)
  FROM storage.objects WHERE bucket_id='product-media'),'[]'::jsonb));
\else
SELECT jsonb_build_object('checks', :'checks'::jsonb, 'inventory', NULL);
\endif
ROLLBACK;
