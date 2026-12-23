-- C-02 follow-up: the remaining policies that refuse admins because of role casing.
--
-- Two faults, one cause (lower-case role names in the policy):
--   * policies reading public.users.role refuse every 'ADMIN' / 'SUPER_ADMIN' account;
--   * policies reading get_user_role(), which always returns upper case, refuse everyone.
--
-- Same predicates as 20261223100000: is_admin() for admin-only access, and an
-- upper-case comparison where other roles are named. Both also refuse deactivated
-- and soft-deleted accounts. The set of roles each policy names is unchanged.
-- product_tag_mapping has the same fault and is fixed by 20261223150000.

BEGIN;

-- Policies that read public.users.role -----------------------------------------
DROP POLICY IF EXISTS "Admins manage app_settings" ON public.app_settings;
CREATE POLICY "Admins manage app_settings" ON public.app_settings
  FOR ALL TO authenticated
  USING (left(setting_key, 7) <> 'wa_otp_' AND public.is_admin())
  WITH CHECK (left(setting_key, 7) <> 'wa_otp_' AND public.is_admin());

DROP POLICY IF EXISTS "Admins can read audit_logs" ON public.audit_logs;
CREATE POLICY "Admins can read audit_logs" ON public.audit_logs
  FOR SELECT TO authenticated
  USING (public.is_admin());

DROP POLICY IF EXISTS "Admins can insert notifications" ON public.notification_outbox;
CREATE POLICY "Admins can insert notifications" ON public.notification_outbox
  FOR INSERT TO authenticated
  WITH CHECK (public.is_admin());

DROP POLICY IF EXISTS "Admins manage notifications" ON public.notifications;
CREATE POLICY "Admins manage notifications" ON public.notifications
  FOR ALL TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());

DROP POLICY IF EXISTS "Admins can view and edit all order history" ON public.order_status_history;
CREATE POLICY "Admins can view and edit all order history" ON public.order_status_history
  FOR ALL TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());

DROP POLICY IF EXISTS "Admin All Access Packing" ON public.packing_lists;
CREATE POLICY "Admin All Access Packing" ON public.packing_lists
  FOR ALL TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());

DROP POLICY IF EXISTS "Admins manage system_alerts" ON public.system_alerts;
CREATE POLICY "Admins manage system_alerts" ON public.system_alerts
  FOR ALL TO authenticated
  USING (public.is_admin())
  WITH CHECK (public.is_admin());

-- Policies that read get_user_role() -------------------------------------------
DROP POLICY IF EXISTS "Sales execs insert own client interactions" ON public.client_interactions;
CREATE POLICY "Sales execs insert own client interactions" ON public.client_interactions
  FOR INSERT TO authenticated
  WITH CHECK (
    upper(public.get_user_role(auth.uid())) = ANY (ARRAY['ADMIN','SUPER_ADMIN'])
    OR public.is_account_manager(auth.uid(), company_id)
  );

DROP POLICY IF EXISTS "Sales execs see own client interactions" ON public.client_interactions;
CREATE POLICY "Sales execs see own client interactions" ON public.client_interactions
  FOR SELECT TO authenticated
  USING (
    upper(public.get_user_role(auth.uid())) = ANY (ARRAY['ADMIN','SUPER_ADMIN','FINANCE_HEAD'])
    OR public.is_account_manager(auth.uid(), company_id)
  );

DROP POLICY IF EXISTS "Scoped read inward_material_advice" ON public.inward_material_advice;
CREATE POLICY "Scoped read inward_material_advice" ON public.inward_material_advice
  FOR SELECT TO authenticated
  USING (
    upper(public.get_user_role(auth.uid())) = ANY (ARRAY['ADMIN','SUPER_ADMIN','FINANCE_HEAD','DISPATCH_HEAD'])
    OR public.is_account_manager(auth.uid(), company_id)
  );

DROP POLICY IF EXISTS "Admins manage realtime contracts" ON public.realtime_subscription_contracts;
CREATE POLICY "Admins manage realtime contracts" ON public.realtime_subscription_contracts
  FOR ALL TO authenticated
  USING (upper(public.get_user_role(auth.uid())) = ANY (ARRAY['ADMIN','SUPER_ADMIN']))
  WITH CHECK (upper(public.get_user_role(auth.uid())) = ANY (ARRAY['ADMIN','SUPER_ADMIN']));

DROP POLICY IF EXISTS "Super admins manage storage bucket contracts" ON public.storage_bucket_contracts;
CREATE POLICY "Super admins manage storage bucket contracts" ON public.storage_bucket_contracts
  FOR ALL TO authenticated
  USING (upper(public.get_user_role(auth.uid())) = 'SUPER_ADMIN')
  WITH CHECK (upper(public.get_user_role(auth.uid())) = 'SUPER_ADMIN');

COMMIT;
