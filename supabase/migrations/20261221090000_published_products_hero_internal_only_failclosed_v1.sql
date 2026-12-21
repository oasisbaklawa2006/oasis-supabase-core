-- Task 06a: published_products_v1() never returns a hero image that is internal-only (fail closed).
--
-- Follows #735 (hero_media_audience / usage_scope were exposed but hero_image_url was returned as-is).
-- hero_image_url is now NULL when ANY of these hold:
--   1. any product_media row, of any status or product, has file_url equal to the resolved hero URL and
--      audience = 'internal_only' (URL-level match is deliberate: an internal object's URL must not leak
--      through a different product row, and an unapproved duplicate must not re-expose it);
--   2. the product's usage_scope is not 'sellable' (unreachable through the row filter below; kept as a
--      defence-in-depth guard so a future filter change cannot leak).
-- Legacy hero URLs with NO matching product_media row are unchanged (hero_media_audience stays NULL).
-- Core has no per-channel scope concept: the projection takes no channel argument and anon/authenticated
-- share one result, so "unapproved for the caller's channel" is implemented as the two rules above.
-- b2b_portal audience is NOT withheld here (owner decision; see docs/evidence).
--
-- Same signature and return type as 20261220120000, so CREATE OR REPLACE is legal. Attributes and grants are
-- restated explicitly: STABLE SECURITY DEFINER, search_path pinned, EXECUTE for anon/authenticated/service_role,
-- none for PUBLIC.
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

CREATE OR REPLACE FUNCTION public.published_products_v1()
RETURNS TABLE(
  product_id uuid, sku text, product_name text, short_description text, long_description text,
  category text, subcategory text, hero_image_url text, pack_size text, storage_type text,
  shelf_life text, shelf_life_days integer, lead_time_days integer, dietary_tags text[],
  allergen_warnings text, primary_uom text, created_at timestamp with time zone,
  hero_media_audience text, usage_scope text
)
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
  SELECT
    p.id AS product_id,
    p.sku,
    coalesce(nullif(btrim(p.product_name), ''), p.name) AS product_name,
    nullif(btrim(p.short_description), '') AS short_description,
    nullif(btrim(p.description), '') AS long_description,
    p.category,
    coalesce(nullif(btrim(p.subcategory), ''), nullif(btrim(p.sub_category), '')) AS subcategory,
    CASE
      WHEN h.url IS NULL THEN NULL
      WHEN p.usage_scope IS DISTINCT FROM 'sellable' THEN NULL
      WHEN EXISTS (
        SELECT 1 FROM public.product_media im
        WHERE im.file_url = h.url AND im.audience = 'internal_only'
      ) THEN NULL
      ELSE h.url
    END AS hero_image_url,
    p.pack_size,
    p.storage_type,
    p.shelf_life,
    p.shelf_life_days,
    p.lead_time_days,
    p.dietary_tags,
    p.allergen_warnings,
    coalesce(nullif(btrim(p.primary_uom), ''), nullif(btrim(p.uom), '')) AS primary_uom,
    p.created_at,
    (
      SELECT pm.audience
      FROM public.product_media pm
      WHERE pm.product_id = p.id
        AND pm.status = 'approved'
        AND pm.file_url = h.url
      ORDER BY pm.created_at DESC, pm.id
      LIMIT 1
    ) AS hero_media_audience,
    p.usage_scope
  FROM public.products p
  CROSS JOIN LATERAL (
    SELECT coalesce(nullif(btrim(p.hero_image_url), ''), nullif(btrim(p.image_url), '')) AS url
  ) h
  WHERE p.is_active IS TRUE
    AND p.visible_in_catalog IS TRUE
    AND p.is_catalogue_ready IS TRUE
    AND p.usage_scope = 'sellable'
    AND nullif(btrim(p.sku), '') IS NOT NULL
    AND coalesce(nullif(btrim(p.product_name), ''), nullif(btrim(p.name), '')) IS NOT NULL
  ORDER BY coalesce(nullif(btrim(p.product_name), ''), p.name), p.id;
$function$;

REVOKE ALL ON FUNCTION public.published_products_v1() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.published_products_v1() TO anon, authenticated, service_role;

COMMENT ON FUNCTION public.published_products_v1() IS
  'Customer-safe product catalogue projection v1. Returns only active, visible, catalogue-ready, sellable products and excludes pricing, cost, MOQ, and draft-only fields. Includes canonical products.lead_time_days dispatch lead-time authority when set. hero_image_url is NULL (fail closed) when any product_media row with that URL is internal_only. hero_media_audience is the audience of the approved product_media row matching the hero image (NULL when none matches); usage_scope is always sellable here.';
