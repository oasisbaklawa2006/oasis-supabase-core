-- Buyer App gap BA-02: show buyers the full-carton rule the server already enforces.
--
-- customer_validate_order_quantity_v1 rejects a quantity that is not a whole multiple of the B2B
-- product_moq_rules.min_carton_qty, but buyer_product_prices_v1 never returned that value, so the app could only
-- learn of the rule from a rejected order.
--
-- One nullable column, min_carton_qty, is appended. NULL means no carton rule. The value comes from the same
-- latest B2B rule row customer_resolve_buyer_product_authority_v1 enforces, whether or not MOQ is applicable.
-- Every existing column, filter, ordering rule and grant is unchanged. Existing app builds ignore the new field.
--
-- PostgreSQL cannot append a RETURNS TABLE column with CREATE OR REPLACE, so the function is dropped and recreated
-- in this one transaction. Its callers (customer_packaging_offers_v1, buyer_packing_profiles_v1) select named
-- columns and are not changed. dispatch_min_qty is not projected because the server does not enforce it at checkout.

DROP FUNCTION public.buyer_product_prices_v1();

CREATE FUNCTION public.buyer_product_prices_v1()
 RETURNS TABLE(product_id uuid, selling_price numeric, currency text, uom text, gst_rate numeric, tax_inclusive boolean, applied_discount_percent numeric, minimum_order_quantity numeric, minimum_order_uom text, order_increment numeric, order_increment_uom text, valid_from date, valid_until date, min_carton_qty numeric)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public'
AS $function$
  WITH buyer AS (
    SELECT
      c.id AS company_id,
      0::numeric AS discount_percent
    FROM public.companies c
    WHERE c.id = public.customer_buyer_eligible_company_id()
  ), ranked_prices AS (
    SELECT
      r.product_id,
      coalesce(r.calculated_price, r.base_price)::numeric AS listed_price,
      r.currency,
      r.uom,
      r.gst_rate,
      coalesce(r.tax_inclusive, false) AS tax_inclusive,
      r.valid_from,
      r.valid_until,
      row_number() OVER (
        PARTITION BY r.product_id
        ORDER BY r.valid_from DESC NULLS LAST,
                 r.approved_at DESC NULLS LAST,
                 r.updated_at DESC NULLS LAST,
                 r.id DESC
      ) AS rn
    FROM public.product_pricing_rules r
    JOIN public.published_products_v1() pp ON pp.product_id = r.product_id
    WHERE lower(coalesce(r.price_channel, '')) = 'b2b'
      AND lower(coalesce(r.approval_status, '')) = 'approved'
      AND coalesce(r.calculated_price, r.base_price) > 0
      AND (r.valid_from IS NULL OR r.valid_from <= (statement_timestamp() AT TIME ZONE 'Asia/Kolkata')::date)
      AND (r.valid_until IS NULL OR r.valid_until >= (statement_timestamp() AT TIME ZONE 'Asia/Kolkata')::date)
  ), b2b_moq AS (
    SELECT
      m.product_id,
      coalesce(m.moq_applicable, true) AS moq_applicable,
      CASE WHEN coalesce(m.moq_applicable, true) THEN m.moq_value::numeric END AS moq_value,
      CASE WHEN coalesce(m.moq_applicable, true) THEN nullif(btrim(m.moq_uom), '') END AS moq_uom,
      CASE WHEN coalesce(m.moq_applicable, true) THEN m.increment_value::numeric END AS increment_value,
      CASE WHEN coalesce(m.moq_applicable, true) THEN nullif(btrim(m.increment_uom), '') END AS increment_uom,
      m.min_carton_qty::numeric AS min_carton_qty,
      row_number() OVER (
        PARTITION BY m.product_id
        ORDER BY m.updated_at DESC NULLS LAST, m.created_at DESC NULLS LAST, m.id DESC
      ) AS rn
    FROM public.product_moq_rules m
    WHERE lower(coalesce(m.channel, '')) = 'b2b'
  )
  SELECT
    rp.product_id,
    round(rp.listed_price * (1 - b.discount_percent / 100), 2) AS selling_price,
    coalesce(nullif(btrim(rp.currency), ''), 'INR') AS currency,
    rp.uom,
    rp.gst_rate,
    rp.tax_inclusive,
    b.discount_percent AS applied_discount_percent,
    CASE WHEN bm.product_id IS NOT NULL AND NOT coalesce(bm.moq_applicable, true) THEN NULL ELSE coalesce(bm.moq_value, p.moq_value::numeric, p.moq_packs::numeric, p.moq::numeric) END AS minimum_order_quantity,
    CASE WHEN bm.product_id IS NOT NULL AND NOT coalesce(bm.moq_applicable, true) THEN NULL ELSE coalesce(
      bm.moq_uom,
      nullif(btrim(p.moq_uom), ''),
      CASE WHEN p.moq_packs IS NOT NULL THEN 'pack' END,
      nullif(btrim(p.b2b_uom), ''),
      nullif(btrim(rp.uom), '')
    ) END AS minimum_order_uom,
    CASE WHEN bm.product_id IS NOT NULL AND NOT coalesce(bm.moq_applicable, true) THEN NULL ELSE coalesce(bm.increment_value, p.increment_value::numeric, 1::numeric) END AS order_increment,
    CASE WHEN bm.product_id IS NOT NULL AND NOT coalesce(bm.moq_applicable, true) THEN NULL ELSE coalesce(
      bm.increment_uom,
      nullif(btrim(p.increment_uom), ''),
      nullif(btrim(p.moq_uom), ''),
      nullif(btrim(p.b2b_uom), ''),
      nullif(btrim(rp.uom), '')
    ) END AS order_increment_uom,
    rp.valid_from,
    rp.valid_until,
    CASE WHEN bm.min_carton_qty > 0 THEN bm.min_carton_qty END AS min_carton_qty
  FROM ranked_prices rp
  CROSS JOIN buyer b
  JOIN public.products p ON p.id = rp.product_id
  LEFT JOIN b2b_moq bm ON bm.product_id = rp.product_id AND bm.rn = 1
  WHERE rp.rn = 1
  ORDER BY rp.product_id;
$function$;

REVOKE ALL ON FUNCTION public.buyer_product_prices_v1() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.buyer_product_prices_v1() TO authenticated, service_role;

COMMENT ON FUNCTION public.buyer_product_prices_v1() IS
  'Approved, published B2B prices and quantity rules for the calling buyer. min_carton_qty is NULL when no full-carton rule applies.';

NOTIFY pgrst, 'reload schema';
