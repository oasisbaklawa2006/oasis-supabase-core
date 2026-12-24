-- Central's "Beam Task" (standby stock fill, internal assembly) as a production job.
--
-- Central writes these tasks as sales orders today. Every such save is refused:
-- orders accepts neither a caller-supplied order number nor the origin Central sends,
-- and only sales-order functions may create orders. An internal task is not a sale and
-- must not use a sales-order number. The factory TVs read production_jobs, so the task
-- belongs there, with no order and no reservation, like quick-logged production.
-- Existing rows are not changed.

BEGIN;

ALTER TABLE public.production_jobs
  ADD COLUMN IF NOT EXISTS internal_task_type text
    CONSTRAINT production_jobs_internal_task_type_check
    CHECK (internal_task_type IN ('standby', 'interdepartmental'));

COMMENT ON COLUMN public.production_jobs.internal_task_type IS
  'Set only on jobs created by create_internal_production_task_v1; NULL for customer, shortage and quick-log jobs.';

CREATE UNIQUE INDEX IF NOT EXISTS production_jobs_internal_task_correlation_uidx
  ON public.production_jobs (correlation_id) WHERE internal_task_type IS NOT NULL;

CREATE OR REPLACE FUNCTION public.create_internal_production_task_v1(
  p_product_id uuid,
  p_department text,
  p_quantity numeric,
  p_task_type text,
  p_idempotency_key uuid
)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid := auth.uid();
  v_department text;
  v_correlation text;
  v_job public.production_jobs%ROWTYPE;
BEGIN
  -- Same authority as create_production_shortage_demand, the other way to give production work.
  IF v_actor IS NULL OR NOT public.is_internal_staff(v_actor) OR NOT public.is_inventory_manage_role(
    (SELECT role FROM public.users WHERE id = v_actor AND is_active IS TRUE)
  ) THEN
    RAISE EXCEPTION 'INTERNAL_TASK_ROLE_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_product_id IS NULL OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION 'INTERNAL_TASK_EVIDENCE_REQUIRED' USING ERRCODE = '22023';
  END IF;
  IF p_task_type IS NULL OR p_task_type NOT IN ('standby', 'interdepartmental') THEN
    RAISE EXCEPTION 'INTERNAL_TASK_TYPE_INVALID' USING ERRCODE = '22023';
  END IF;
  IF p_quantity IS NULL OR p_quantity <= 0 OR p_quantity IN ('NaN'::numeric, 'Infinity'::numeric) THEN
    RAISE EXCEPTION 'INTERNAL_TASK_QUANTITY_INVALID' USING ERRCODE = '22023';
  END IF;
  v_department := public.canonical_production_department(p_department);
  IF v_department IS NULL THEN
    RAISE EXCEPTION 'INTERNAL_TASK_DEPARTMENT_INVALID' USING ERRCODE = '22023';
  END IF;

  v_correlation := 'internal-task:' || p_idempotency_key::text;
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_correlation, 0));

  SELECT * INTO v_job FROM public.production_jobs
  WHERE correlation_id = v_correlation AND internal_task_type IS NOT NULL;
  IF FOUND THEN
    IF v_job.product_id IS DISTINCT FROM p_product_id
       OR v_job.canonical_department IS DISTINCT FROM v_department
       OR v_job.assigned_qty IS DISTINCT FROM p_quantity
       OR v_job.internal_task_type IS DISTINCT FROM p_task_type
       OR v_job.requested_by IS DISTINCT FROM v_actor THEN
      RAISE EXCEPTION 'INTERNAL_TASK_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN jsonb_build_object('job_id', v_job.id, 'department', v_department, 'already_applied', true);
  END IF;

  -- A department without an active production line has no TV, so a new task would never be seen.
  -- Checked after the retry above, so a saved task still reports its result once the line closes.
  PERFORM 1 FROM public.production_departments WHERE code = v_department AND active;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'INTERNAL_TASK_DEPARTMENT_INVALID' USING ERRCODE = '22023';
  END IF;

  PERFORM 1 FROM public.products WHERE id = p_product_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'PRODUCT_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;

  INSERT INTO public.production_jobs (
    product_id, department, requested_by, assigned_qty, priority, status, stage,
    correlation_id, internal_task_type
  ) VALUES (
    p_product_id, v_department, v_actor, p_quantity, 'normal', 'pending', 'prep',
    v_correlation, p_task_type
  ) RETURNING * INTO v_job;

  INSERT INTO public.audit_logs (actor_id, module_name, entity_name, entity_id, action_type, new_value)
  VALUES (v_actor, 'production', 'production_jobs', v_job.id::text, 'internal_task_created',
    jsonb_build_object('product_id', p_product_id, 'department', v_department,
      'quantity', p_quantity, 'task_type', p_task_type));

  RETURN jsonb_build_object('job_id', v_job.id, 'department', v_department, 'already_applied', false);
END;
$function$;

REVOKE ALL ON FUNCTION public.create_internal_production_task_v1(uuid, text, numeric, text, uuid)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.create_internal_production_task_v1(uuid, text, numeric, text, uuid)
  TO authenticated;

COMMIT;
