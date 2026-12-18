-- Contributor reference access for Product Builder. No master-data write grants.
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

CREATE OR REPLACE FUNCTION public.can_read_product_builder_reference_v1()
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.users u
    WHERE u.id = auth.uid() AND u.is_active IS TRUE AND u.deleted_at IS NULL
      AND public.has_catalogue_permission('catalogue.products.submit')
  );
$$;
REVOKE ALL ON FUNCTION public.can_read_product_builder_reference_v1() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_read_product_builder_reference_v1() TO authenticated, service_role;

CREATE POLICY "Contributors read active taxonomy" ON public.product_taxonomy_options
  FOR SELECT TO authenticated
  USING (status = 'active' AND (SELECT public.can_read_product_builder_reference_v1()));

CREATE POLICY "Contributors read active fitments" ON public.carton_fitments
  FOR SELECT TO authenticated
  USING (status = 'active' AND (SELECT public.can_read_product_builder_reference_v1()));

-- Preserve the existing policy name used by the Product Master contract.
ALTER POLICY "Internal staff read products" ON public.products
  USING (public.is_internal_staff(auth.uid()) OR
    (usage_scope = 'internal_only' AND (SELECT public.can_read_product_builder_reference_v1())));

-- The Studio dropdown calls this RPC rather than querying the table directly.
CREATE OR REPLACE FUNCTION public.product_taxonomy_active_options_v1(p_kind text DEFAULT NULL)
RETURNS TABLE(kind text, value text, label text)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT o.kind, o.value, o.label
  FROM public.product_taxonomy_options o
  WHERE o.status = 'active'
    AND (p_kind IS NULL OR o.kind = p_kind)
    AND auth.uid() IS NOT NULL
    AND (public.is_internal_staff(auth.uid()) IS TRUE
         OR public.can_read_product_builder_reference_v1())
    AND NOT public.account_is_deactivated_v1()
  ORDER BY o.kind, o.label;
$$;
REVOKE ALL ON FUNCTION public.product_taxonomy_active_options_v1(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.product_taxonomy_active_options_v1(text) TO authenticated, service_role;

-- Replace the broad staff write policy. Existing authenticated SELECT remains.
DROP POLICY "Staff manage product_bom" ON public.product_bom;
CREATE POLICY "Admins manage product_bom" ON public.product_bom
  FOR ALL TO authenticated
  USING ((SELECT public.is_product_builder_admin_v1()))
  WITH CHECK ((SELECT public.is_product_builder_admin_v1()));
-- TRUNCATE bypasses RLS, so it cannot be exposed to the shared client role.
REVOKE TRUNCATE ON TABLE public.product_bom FROM PUBLIC, anon, authenticated;
