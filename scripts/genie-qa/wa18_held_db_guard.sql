SELECT
  NOT EXISTS (SELECT 1 FROM pg_extension WHERE extname IN ('pg_cron','pg_net','http','dblink'))
  AND to_regclass('cron.job') IS NULL
  AND (SELECT enabled IS FALSE FROM public.finance_commercial_policy_rollout WHERE singleton)
  AND (SELECT enabled IS FALSE FROM public.finance_credit_exposure_rollout WHERE singleton)
  AND to_regprocedure('public.trace_scan_claim_v2(uuid,uuid,text,jsonb,uuid)') IS NOT NULL
  AND position('SCAN_CLAIM_PROTOCOL_UPGRADE_REQUIRED' in pg_get_functiondef('public.trace_scan_claim_v1(uuid,uuid,text,jsonb,uuid)'::regprocedure)) > 0
  AND has_function_privilege('service_role','public.trace_scan_claim_v2(uuid,uuid,text,jsonb,uuid)','EXECUTE')
  AND NOT has_function_privilege('anon','public.trace_scan_claim_v2(uuid,uuid,text,jsonb,uuid)','EXECUTE')
  AND NOT has_function_privilege('authenticated','public.trace_scan_claim_v2(uuid,uuid,text,jsonb,uuid)','EXECUTE')
  AND NOT has_table_privilege('anon','public.ols_central_scan_submissions','SELECT,INSERT,UPDATE,DELETE')
  AND NOT has_table_privilege('authenticated','public.ols_central_scan_submissions','SELECT,INSERT,UPDATE,DELETE')
  AND NOT EXISTS (SELECT 1 FROM public.ols_central_scan_submissions);
