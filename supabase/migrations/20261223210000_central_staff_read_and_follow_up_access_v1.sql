-- Central staff access gaps found by the end-to-end check of 24 Dec 2026.
--
-- 1. Six dispatch/assembly tables have a staff SELECT policy but never received the
--    table-level SELECT grant, so PostgreSQL answers 42501 before the policy runs and
--    Central Dispatch, Assembly and the carton explorer cannot load them. Same defect
--    and same repair as 20260927120000_b2b_read_grant_uat52_repair.sql. Row access is
--    still decided by the existing policies. No write is granted.
-- 2. client_interactions has no UPDATE policy: moving or clearing a follow-up date
--    changes no row and reports no error.
-- 3. notifications can be marked read by admins only, so every other signed-in user
--    keeps a permanent unread count. A notice addressed to a whole company stays out of
--    this: is_read is one shared flag, so one buyer must not clear it for colleagues
--    (same rule as mark_buyer_notification_read_v1).
-- 4. The finance roles that request an advance payment cannot insert the in-app notice
--    that goes with the request.
-- 5. The outbox UPDATE policy compares the JWT role with 'admin'. That claim is always
--    'authenticated', so a failed email can never be recorded as failed.
--
-- For 2, 3 and 5 the table-level UPDATE privilege is replaced by a column privilege, so
-- the new policies cannot be used to rewrite the message, owner or history of a row.

-- 1. Read grants ------------------------------------------------------------------------
REVOKE ALL ON TABLE
  public.b2b_dispatch_packing_list_versions,
  public.b2b_dispatch_carton_items,
  public.b2b_dispatch_events,
  public.b2b_dispatch_product_scan_events,
  public.b2b_dispatch_residual_closures,
  public.b2b_assembly_handovers
FROM anon;

GRANT SELECT ON TABLE
  public.b2b_dispatch_packing_list_versions,
  public.b2b_dispatch_carton_items,
  public.b2b_dispatch_events,
  public.b2b_dispatch_product_scan_events,
  public.b2b_dispatch_residual_closures,
  public.b2b_assembly_handovers
TO authenticated;

-- 2. CRM follow-up date -----------------------------------------------------------------
REVOKE UPDATE ON TABLE public.client_interactions FROM anon, authenticated;
GRANT UPDATE (follow_up_date) ON TABLE public.client_interactions TO authenticated;

DROP POLICY IF EXISTS client_interactions_follow_up_update_v1 ON public.client_interactions;
CREATE POLICY client_interactions_follow_up_update_v1
  ON public.client_interactions FOR UPDATE TO authenticated
  USING (
    upper(public.get_user_role(auth.uid())) IN ('ADMIN', 'SUPER_ADMIN')
    OR (
      upper(public.get_user_role(auth.uid())) = 'SALES_EXECUTIVE'
      AND public.is_account_manager(auth.uid(), company_id)
    )
  )
  WITH CHECK (
    upper(public.get_user_role(auth.uid())) IN ('ADMIN', 'SUPER_ADMIN')
    OR (
      upper(public.get_user_role(auth.uid())) = 'SALES_EXECUTIVE'
      AND public.is_account_manager(auth.uid(), company_id)
    )
  );

-- 3. Mark own notifications read --------------------------------------------------------
REVOKE UPDATE ON TABLE public.notifications FROM anon, authenticated;
GRANT UPDATE (is_read) ON TABLE public.notifications TO authenticated;

DROP POLICY IF EXISTS notifications_mark_own_read_v1 ON public.notifications;
CREATE POLICY notifications_mark_own_read_v1
  ON public.notifications FOR UPDATE TO authenticated
  USING (user_id = auth.uid())
  WITH CHECK (user_id = auth.uid());

-- 4. Finance advance-payment notice -----------------------------------------------------
DROP POLICY IF EXISTS notifications_finance_payment_request_insert_v1 ON public.notifications;
CREATE POLICY notifications_finance_payment_request_insert_v1
  ON public.notifications FOR INSERT TO authenticated
  WITH CHECK (
    upper(public.get_user_role(auth.uid())) IN ('FINANCE_HEAD', 'FINANCE_EXEC')
    AND type = 'payment_request'
    AND company_id IS NOT NULL
    AND user_id IS NULL
    AND is_read IS NOT TRUE
  );

-- 5. Record a failed outbox email -------------------------------------------------------
REVOKE UPDATE ON TABLE public.notification_outbox FROM anon, authenticated;
GRANT UPDATE (status, error_log) ON TABLE public.notification_outbox TO authenticated;

DROP POLICY IF EXISTS "Admins can manage outbox" ON public.notification_outbox;
DROP POLICY IF EXISTS notification_outbox_admin_mark_failed_v1 ON public.notification_outbox;
CREATE POLICY notification_outbox_admin_mark_failed_v1
  ON public.notification_outbox FOR UPDATE TO authenticated
  USING (
    upper(public.get_user_role(auth.uid())) IN ('ADMIN', 'SUPER_ADMIN')
    AND status = 'pending'
  )
  WITH CHECK (
    upper(public.get_user_role(auth.uid())) IN ('ADMIN', 'SUPER_ADMIN')
    AND status = 'failed'
  );
