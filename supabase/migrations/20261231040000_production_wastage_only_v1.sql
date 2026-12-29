-- Wastage can be recorded even when nothing good was made.
--
-- 1. log_production_wastage_v1: the handheld's quick entry had no way to save a
--    loss with no output (quick_log_production_to_rgs requires produced > 0).
--    It files the loss under a closed job ('rejected', assigned 0) so day-end
--    wastage totals see it and it never reaches a queue, a wall or Ready Goods.
-- 2. declare_production_ready: the 10% limit now applies to good output only.

CREATE OR REPLACE FUNCTION public.log_production_wastage_v1(
  p_product_id uuid,
  p_department text,
  p_wasted_qty numeric,
  p_reason text,
  p_correlation_id text
)
RETURNS public.production_job_outputs
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_department text;
  v_reason text := nullif(btrim(p_reason), '');
  v_job_id uuid;
  v_batch text;
  v_output public.production_job_outputs%ROWTYPE;
BEGIN
  SELECT role INTO v_actor_role FROM public.users WHERE id = v_actor_id;
  IF v_actor_id IS NULL OR NOT public.is_internal_staff(v_actor_id) THEN
    RAISE EXCEPTION 'Not authorised' USING ERRCODE = '42501';
  END IF;
  IF nullif(btrim(p_correlation_id), '') IS NULL THEN
    RAISE EXCEPTION 'A correlation id is required';
  END IF;
  IF p_wasted_qty IS NULL OR NOT (p_wasted_qty > 0 AND p_wasted_qty < 'Infinity'::numeric) THEN
    RAISE EXCEPTION 'Wasted quantity must be positive';
  END IF;
  IF v_reason IS NULL THEN
    RAISE EXCEPTION 'A wastage reason is required';
  END IF;
  v_department := public.canonical_production_department(p_department);
  IF v_department IS NULL THEN
    RAISE EXCEPTION 'Unknown production department %', p_department;
  END IF;
  IF public.role_canonical_department(v_actor_role) IS DISTINCT FROM v_department
     AND upper(coalesce(v_actor_role, '')) NOT IN ('SUPER_ADMIN', 'ADMIN', 'OPERATIONS_MANAGER', 'PRODUCTION_MANAGER') THEN
    RAISE EXCEPTION 'Actor is not authorised for department %', v_department USING ERRCODE = '42501';
  END IF;

  -- A retried call returns what was already recorded, and two at once record once.
  PERFORM pg_advisory_xact_lock(hashtextextended('production-wastage:' || p_correlation_id, 0));
  SELECT * INTO v_output FROM public.production_job_outputs WHERE correlation_id = p_correlation_id || ':waste';
  IF FOUND THEN RETURN v_output; END IF;

  v_batch := 'WASTE-' || to_char(now() AT TIME ZONE 'Asia/Kolkata', 'YYYYMMDD');

  INSERT INTO public.production_jobs (
    order_id, product_id, department, requested_by, assigned_qty, priority, status, stage,
    batch_number, rejection_reason, locked, correlation_id
  ) VALUES (
    NULL, p_product_id, v_department, v_actor_id, 0, 'normal', 'rejected', 'processing',
    v_batch, 'Wastage only: ' || v_reason, true, p_correlation_id || ':waste-job'
  )
  RETURNING id INTO v_job_id;

  INSERT INTO public.production_job_outputs (
    job_id, produced_qty, wasted_qty, batch_number, notes, recorded_by, correlation_id, execution_metadata
  ) VALUES (
    v_job_id, 0, p_wasted_qty, v_batch, 'Wastage reason: ' || v_reason, v_actor_id, p_correlation_id || ':waste',
    jsonb_build_object('waste_reason', v_reason)
  )
  RETURNING * INTO v_output;

  INSERT INTO public.daily_production_logs (product_id, produced_qty, wastage_qty, department, logged_by)
  VALUES (p_product_id, 0, p_wasted_qty, v_department, v_actor_id);

  RETURN v_output;
END;
$$;

REVOKE ALL ON FUNCTION public.log_production_wastage_v1(uuid, text, numeric, text, text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.log_production_wastage_v1(uuid, text, numeric, text, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.declare_production_ready(
  p_job_id uuid,
  p_correlation_id text
)
RETURNS public.production_jobs
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_job public.production_jobs%ROWTYPE;
BEGIN
  SELECT role INTO v_actor_role FROM public.users WHERE id = v_actor_id;
  IF v_actor_id IS NULL OR NOT public.is_internal_staff(v_actor_id) THEN
    RAISE EXCEPTION 'Not authorised' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_job FROM public.production_jobs WHERE id = p_job_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Production job not found'; END IF;
  IF public.role_canonical_department(v_actor_role) IS DISTINCT FROM v_job.canonical_department
     AND upper(coalesce(v_actor_role,'')) NOT IN ('SUPER_ADMIN','ADMIN','OPERATIONS_MANAGER','PRODUCTION_MANAGER') THEN
    RAISE EXCEPTION 'Actor is not authorised for department %', v_job.canonical_department USING ERRCODE = '42501';
  END IF;
  IF v_job.status = 'completed' THEN
    RETURN v_job; -- idempotent replay: already declared ready
  END IF;
  IF v_job.status <> 'in_production' THEN
    RAISE EXCEPTION 'Job is not in production';
  END IF;
  IF v_job.produced_qty IS NULL OR v_job.produced_qty <= 0 THEN
    RAISE EXCEPTION 'Cannot declare ready with no recorded output';
  END IF;
  -- The limit guards against over-production. Wastage is a loss, not output: counting it here
  -- would leave a job that lost a batch and remade it impossible to finish.
  IF v_job.produced_qty > v_job.assigned_qty * 1.1 THEN
    RAISE EXCEPTION 'Produced exceeds assigned quantity tolerance';
  END IF;

  UPDATE public.production_jobs
  SET status = 'completed', stage = 'ready', completed_at = now(), locked = true, updated_at = now()
  WHERE id = p_job_id
  RETURNING * INTO v_job;

  RETURN v_job;
END;
$$;
