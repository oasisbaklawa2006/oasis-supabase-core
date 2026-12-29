-- Department TV boards: what a production wall needs to order its own work.
--
-- tv_department_production_queue_named_v1() gives a device the product name and SKU only, so an installed
-- production TV cannot show which job leaves today, who it is for, or what the product looks like. A RETURNS TABLE
-- function cannot gain columns in place, so this is a new read-only companion; the older functions are untouched.
--
-- Rows and scope are exactly those of the named queue: the caller's own current_tv_group(), never RGS, never a
-- non-TV caller. Added columns: the product photo, the order number, the customer's business name and the dispatch
-- date. No price, payment, contact or address is exposed.

CREATE FUNCTION public.tv_department_production_queue_board_v1()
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
         c.business_name,
         coalesce(o.admin_promised_date, o.requested_dispatch_date, o.system_estimated_date, o.estimated_despatch_date)::date
  FROM public.tv_department_production_queue_named_v1() q
  LEFT JOIN public.products p ON p.id = q.product_id
  LEFT JOIN public.orders o ON o.id = q.order_id
  LEFT JOIN public.companies c ON c.id = o.company_id;
$$;
COMMENT ON FUNCTION public.tv_department_production_queue_board_v1() IS
  'Read-only production wall queue: the rows of tv_department_production_queue_named_v1() plus product photo, order number, customer business name and dispatch date. No price, payment, contact or address.';

REVOKE ALL ON FUNCTION public.tv_department_production_queue_board_v1() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.tv_department_production_queue_board_v1() TO authenticated;
