-- Central's Dispatch screen fails with "permission denied for table b2b_dispatch_handoffs".
-- These four tables have RLS with an internal-staff SELECT policy but no SELECT privilege,
-- so the policy can never be reached. Grant read only; writes stay with the governed functions.
BEGIN;
SET LOCAL lock_timeout = '5s';

GRANT SELECT ON
  public.b2b_dispatch_handoffs,
  public.b2b_dispatch_handoff_lines,
  public.b2b_dispatch_load_scans,
  public.b2b_dispatch_quality_checks
TO authenticated;

COMMIT;
