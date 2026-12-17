-- Approved aliases are promoted into product_aliases. Drafts live separately.
-- Retain staff and service access while removing the raw Buyer read path.
DROP POLICY IF EXISTS "Authenticated can read product_aliases" ON public.product_aliases;
CREATE POLICY "Staff can read product_aliases" ON public.product_aliases
  FOR SELECT TO authenticated USING (public.is_internal_staff(auth.uid()) IS TRUE);
REVOKE ALL ON TABLE public.product_aliases FROM PUBLIC, anon;

CREATE OR REPLACE FUNCTION public.buyer_product_aliases_v1()
RETURNS TABLE(product_id uuid, alias_text text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT DISTINCT a.product_id, a.alias_text
  FROM public.product_aliases a
  JOIN public.published_products_v1() p ON p.product_id = a.product_id
  WHERE (SELECT public.customer_buyer_eligible_company_id()) IS NOT NULL
    AND nullif(btrim(a.alias_text), '') IS NOT NULL
  ORDER BY a.product_id, a.alias_text;
$$;
REVOKE ALL ON FUNCTION public.buyer_product_aliases_v1() FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.buyer_product_aliases_v1() TO authenticated;
