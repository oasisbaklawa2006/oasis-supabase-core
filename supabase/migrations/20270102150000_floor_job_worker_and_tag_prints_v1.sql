-- Factory floor: name who is doing a job, and keep a log of tray tag prints.
--
-- assigned_to already records the login that started a job. Floor workers often have no login,
-- so the department head types a name into its own column. Every tray tag print is logged, and
-- printing a batch a second time needs a reason. Forward-only and additive.
BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

ALTER TABLE public.production_jobs ADD COLUMN IF NOT EXISTS worker_name text
  CONSTRAINT production_jobs_worker_name_check CHECK (worker_name IS NULL OR char_length(worker_name) BETWEEN 1 AND 80);

CREATE FUNCTION public.set_production_job_worker_v1(p_job_id uuid, p_worker_name text)
RETURNS public.production_jobs
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_department text;
  v_job public.production_jobs%ROWTYPE;
  v_name text := nullif(btrim(coalesce(p_worker_name, '')), '');
BEGIN
  -- Checked before the row lock and again under it: the job's department can change in between.
  SELECT canonical_department INTO v_department FROM public.production_jobs WHERE id = p_job_id;
  PERFORM public.assert_production_batch_authority_v1(v_department);
  SELECT * INTO v_job FROM public.production_jobs WHERE id = p_job_id FOR UPDATE;
  IF v_job.id IS NULL THEN RAISE EXCEPTION 'Production job not found'; END IF;
  PERFORM public.assert_production_batch_authority_v1(v_job.canonical_department);
  IF v_job.status IN ('completed', 'transferred', 'rejected') THEN
    RAISE EXCEPTION 'This job is finished';
  END IF;
  IF char_length(v_name) > 80 THEN RAISE EXCEPTION 'Name is too long'; END IF;

  UPDATE public.production_jobs SET worker_name = v_name, updated_at = now()
   WHERE id = p_job_id RETURNING * INTO v_job;
  RETURN v_job;
END;
$function$;

CREATE TABLE public.production_tag_prints_v1 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  batch_id uuid NOT NULL REFERENCES public.production_batches_v1(id) ON DELETE RESTRICT,
  trays integer NOT NULL CHECK (trays BETWEEN 1 AND 99),
  reason text CHECK (reason IS NULL OR char_length(reason) BETWEEN 3 AND 200),
  printed_by uuid NOT NULL,
  printed_at timestamptz NOT NULL DEFAULT now(),
  client_request_id text NOT NULL UNIQUE
);
CREATE INDEX production_tag_prints_v1_batch_idx ON public.production_tag_prints_v1 (batch_id, printed_at);
ALTER TABLE public.production_tag_prints_v1 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.production_tag_prints_v1 FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.production_tag_prints_v1 TO authenticated;
CREATE POLICY production_tag_prints_v1_staff_read ON public.production_tag_prints_v1
  FOR SELECT TO authenticated USING (public.is_internal_staff(auth.uid()));

-- Called before the tags reach the printer, so it records that a print was asked for.
CREATE FUNCTION public.record_production_tag_print_v1(
  p_batch_id uuid, p_trays integer, p_reason text, p_client_request_id text)
RETURNS public.production_tag_prints_v1
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_department text;
  v_actor uuid;
  v_print public.production_tag_prints_v1%ROWTYPE;
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
BEGIN
  SELECT j.canonical_department INTO v_department
    FROM public.production_batches_v1 b JOIN public.production_jobs j ON j.id = b.job_id
   WHERE b.id = p_batch_id;
  v_actor := public.assert_production_batch_authority_v1(v_department);
  IF nullif(btrim(coalesce(p_client_request_id, '')), '') IS NULL THEN
    RAISE EXCEPTION 'A client_request_id is required';
  END IF;

  -- One batch at a time, so two devices cannot both count themselves as the first print.
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('tag-print:' || p_batch_id::text, 0));
  SELECT * INTO v_print FROM public.production_tag_prints_v1 WHERE client_request_id = p_client_request_id;
  IF FOUND THEN
    IF v_print.batch_id = p_batch_id AND v_print.trays = p_trays AND v_print.printed_by = v_actor THEN
      RETURN v_print;
    END IF;
    RAISE EXCEPTION 'client_request_id was already used with different input' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.production_batches_v1 WHERE id = p_batch_id) THEN
    RAISE EXCEPTION 'Batch not found';
  END IF;
  IF v_reason IS NULL AND EXISTS (SELECT 1 FROM public.production_tag_prints_v1 WHERE batch_id = p_batch_id) THEN
    RAISE EXCEPTION 'REPRINT_REASON_REQUIRED' USING ERRCODE = '22023';
  END IF;

  INSERT INTO public.production_tag_prints_v1 (batch_id, trays, reason, printed_by, client_request_id)
  VALUES (p_batch_id, p_trays, v_reason, v_actor, p_client_request_id)
  RETURNING * INTO v_print;
  RETURN v_print;
END;
$function$;

REVOKE ALL ON FUNCTION public.set_production_job_worker_v1(uuid, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.record_production_tag_print_v1(uuid, integer, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_production_job_worker_v1(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.record_production_tag_print_v1(uuid, integer, text, text) TO authenticated;
COMMIT;
