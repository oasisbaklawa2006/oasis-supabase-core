-- P1-04 (Core half): buyer-safe read projection of approved product aliases.
--
-- public.product_aliases is a governed table whose raw rows (ids, canonical_name, created_at) and write
-- audit are internal. Genie / Buyer clients need only: which spoken or typed alias maps to which PUBLISHED
-- product. This RPC returns exactly that, read-only, for authenticated callers (anon denied), and never
-- exposes aliases of unpublished products or any audit column.
CREATE OR REPLACE FUNCTION public.buyer_approved_product_aliases_v1()
RETURNS TABLE(product_id uuid, alias_text text, alias_key text, product_name text)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF auth.uid() IS NULL OR public.account_is_deactivated_v1() THEN
    RAISE EXCEPTION 'ALIAS_PROJECTION_FORBIDDEN' USING ERRCODE = '42501';
  END IF;

  RETURN QUERY
  SELECT
    a.product_id,
    a.alias_text,
    lower(btrim(regexp_replace(a.alias_text, '[[:space:]]+', ' ', 'g'))) AS alias_key,
    pp.product_name
  FROM public.product_aliases a
  JOIN public.published_products_v1() pp ON pp.product_id = a.product_id
  WHERE a.product_id IS NOT NULL
    AND nullif(btrim(a.alias_text), '') IS NOT NULL
  ORDER BY 3, a.alias_text
  LIMIT 5000;
END;
$$;

COMMENT ON FUNCTION public.buyer_approved_product_aliases_v1() IS
  'Read-only projection of approved product aliases for PUBLISHED products only: product_id, alias_text, normalised alias_key, published product_name. No audit or internal fields. authenticated only.';

REVOKE ALL ON FUNCTION public.buyer_approved_product_aliases_v1() FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.buyer_approved_product_aliases_v1() TO authenticated;
