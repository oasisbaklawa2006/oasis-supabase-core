-- Contract for migration 20261223103100_c03_gstin_remediation_dynamic_sql_lint_v1.sql.

begin;
select plan(3);

select has_function(
  'public',
  'remediate_oasis_admin_master_duplicate_gstin_v1',
  array[]::text[],
  'remediate_oasis_admin_master_duplicate_gstin_v1 exists'
);

select ok(
  pg_get_functiondef('public.remediate_oasis_admin_master_duplicate_gstin_v1()'::regprocedure)
    like '%for v_non_fk_idx in 1..coalesce(array_length(v_non_fk_checks, 1), 0)%',
  'non-FK dynamic SQL uses indexed array loop for db lint'
);

select ok(
  not has_function_privilege('authenticated', 'public.remediate_oasis_admin_master_duplicate_gstin_v1()', 'EXECUTE')
  and has_function_privilege('service_role', 'public.remediate_oasis_admin_master_duplicate_gstin_v1()', 'EXECUTE'),
  'remediation remains service_role only'
);

select * from finish();
rollback;