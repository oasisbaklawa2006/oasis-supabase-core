-- Two findings of the 1 January re-audit.
--
-- 1. Goods could be packed and dispatched in Trace for an order nobody had
--    confirmed. A carton now needs a confirmed order: one still in draft or
--    submitted, or cancelled, cannot get a carton or move one out of draft.
--    Payment is not checked here, so credit customers are unaffected. A carton
--    whose order_ref matches no order is left as before.
-- 2. The kitchen wall board showed the customer's name, which only gate and
--    dispatch may see. The column stays so that installed screens keep working;
--    they show "Customer order" when it is empty.

CREATE FUNCTION public.trace_require_confirmed_order_v1()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM public.orders o
    WHERE o.order_number = btrim(NEW.order_ref)
      AND lower(coalesce(o.status, '')) IN ('draft', 'submitted', 'cancelled')
  ) THEN
    RAISE EXCEPTION 'TRACE_ORDER_NOT_CONFIRMED: %', NEW.order_ref USING ERRCODE = 'P0001';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.trace_require_confirmed_order_v1() FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER trace_require_confirmed_order_on_insert
  BEFORE INSERT ON public.ols_cartons
  FOR EACH ROW EXECUTE FUNCTION public.trace_require_confirmed_order_v1();
CREATE TRIGGER trace_require_confirmed_order_on_update
  BEFORE UPDATE OF status, order_ref ON public.ols_cartons
  FOR EACH ROW
  WHEN (NEW.status IS DISTINCT FROM 'draft'
        AND (NEW.status IS DISTINCT FROM OLD.status OR NEW.order_ref IS DISTINCT FROM OLD.order_ref))
  EXECUTE FUNCTION public.trace_require_confirmed_order_v1();

CREATE OR REPLACE FUNCTION public.tv_department_production_queue_board_v1()
RETURNS TABLE (
  id uuid,
  order_id uuid,
  product_id uuid,
  department text,
  assigned_qty numeric,
  produced_qty numeric,
  batch_number text,
  priority text,
  stage text,
  status text,
  created_at timestamptz,
  product_name text,
  sku text,
  image_url text,
  order_number text,
  customer_name text,
  due_date date
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT q.id, q.order_id, q.product_id, q.department, q.assigned_qty, q.produced_qty, q.batch_number,
         q.priority, q.stage, q.status, q.created_at, q.product_name, q.sku,
         coalesce(p.image_url, p.hero_image_url),
         o.order_number,
         NULL::text,
         coalesce(o.admin_promised_date, o.requested_dispatch_date, o.system_estimated_date, o.estimated_despatch_date)::date
  FROM public.tv_department_production_queue_named_v1() q
  LEFT JOIN public.products p ON p.id = q.product_id
  LEFT JOIN public.orders o ON o.id = q.order_id;
$$;
