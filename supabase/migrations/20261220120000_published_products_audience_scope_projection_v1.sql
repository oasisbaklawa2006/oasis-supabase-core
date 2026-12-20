-- Task 06: expose hero_media_audience and usage_scope on published_products_v1().
--
-- Additive projection change. The 17 existing columns, their order, the row filter, the ordering and
-- the SECURITY DEFINER / STABLE / search_path attributes are unchanged. Two columns are appended:
--   hero_media_audience  audience of the approved product_media row whose file_url is the resolved hero
--                        image (NULL when no approved media row matches, e.g. a legacy hero URL).
--   usage_scope          products.usage_scope (always 'sellable' in this projection because the row
--                        filter already excludes internal_only; exposed so consumers can assert it).
-- It does NOT null hero_image_url for non-public media: consumers decide from hero_media_audience.
--
-- A return-type change cannot use CREATE OR REPLACE, so the function is dropped and recreated in one
-- transaction. Nothing in pg_depend references it (checked); nine SQL/plpgsql callers reference it by
-- column name (pp.product_id, pp.sku, ...) or via to_jsonb(pp) behind Connect's allowed_fields filter,
-- so the extra columns do not change their results. Grants are restored exactly as in Production:
-- anon, authenticated and service_role EXECUTE; PUBLIC has none.
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

DROP FUNCTION public.published_products_v1();

CREATE FUNCTION public.published_products_v1()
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
    coalesce(nullif(btrim(p.hero_image_url), ''), nullif(btrim(p.image_url), '')) AS hero_image_url,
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
        AND pm.file_url = coalesce(nullif(btrim(p.hero_image_url), ''), nullif(btrim(p.image_url), ''))
      ORDER BY pm.created_at DESC, pm.id
      LIMIT 1
    ) AS hero_media_audience,
    p.usage_scope
  FROM public.products p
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
  'Customer-safe product catalogue projection v1. Returns only active, visible, catalogue-ready, sellable products and excludes pricing, cost, MOQ, and draft-only fields. Includes canonical products.lead_time_days dispatch lead-time authority when set. hero_media_audience is the audience of the approved product_media row matching the hero image (NULL when none matches); usage_scope is always sellable here.';
