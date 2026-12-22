-- Server-minted production batch codes (DRAFT: not applied to Production).
--
-- Format:  OAS-<HOUSE>-<YYMMDD>-<SHIFT>-<SEQ4>, rework/split children append -R<n> / -S<n>.
-- YYMMDD:  the shift's START date in Asia/Kolkata.
-- SEQ4:    allocated per house, per shift-start date, per shift (0001-9999).
-- Suffixes never stack: every child is numbered on the base code; parent_batch_id records
--          the batch it was actually made from.
--
-- Fail-closed by design:
--   * Shifts (IST, end-exclusive): A 09:00-13:00, B 14:00-19:00, and C 20:00-01:00 on festival
--     days only. For 30 minutes after a shift ends it can still mint, attributed to that shift
--     (and to its start date). Minting at any other time is refused.
--   * No festival dates are seeded; shift C stays closed until a production manager adds the day.
--   * A department without a house code cannot mint. (Core's taxonomy folds dates into
--     FUSION_SWEETS and semi_prepared into ARABIC_SWEETS, so those mint FU and AR.)
--   * A value starting 'OAS-' is accepted on a job or output only if Core minted it for that job.
--   * Rejection of every other client-supplied batch number is controlled by
--     production_batch_policy_v1.require_minted_codes, which starts FALSE so current
--     consumers keep working until they call the mint RPC.

CREATE TABLE IF NOT EXISTS public.production_shift_windows_v1 (
  shift_code text PRIMARY KEY CHECK (shift_code ~ '^[A-Z]$'),
  starts_at time NOT NULL,
  ends_at time NOT NULL,
  festival_only boolean NOT NULL DEFAULT false,
  grace_minutes integer NOT NULL DEFAULT 30 CHECK (grace_minutes BETWEEN 0 AND 59),
  CONSTRAINT production_shift_windows_v1_nonempty CHECK (starts_at <> ends_at)
);

INSERT INTO public.production_shift_windows_v1 (shift_code, starts_at, ends_at, festival_only) VALUES
  ('A', '09:00', '13:00', false),
  ('B', '14:00', '19:00', false),
  ('C', '20:00', '01:00', true)
ON CONFLICT (shift_code) DO NOTHING;

-- festival_date is the shift's IST start date: a C shift running past midnight belongs to the day it began.
CREATE TABLE IF NOT EXISTS public.production_festival_days_v1 (
  festival_date date PRIMARY KEY,
  added_by uuid NOT NULL REFERENCES public.users (id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.production_batch_policy_v1 (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  require_minted_codes boolean NOT NULL DEFAULT false
);
INSERT INTO public.production_batch_policy_v1 (singleton) VALUES (true) ON CONFLICT (singleton) DO NOTHING;

CREATE TABLE IF NOT EXISTS public.production_batch_sequences_v1 (
  house_code text NOT NULL,
  mfg_date date NOT NULL,
  shift_code text NOT NULL,
  last_seq integer NOT NULL CHECK (last_seq BETWEEN 1 AND 9999),
  PRIMARY KEY (house_code, mfg_date, shift_code)
);

CREATE TABLE IF NOT EXISTS public.production_batches_v1 (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  batch_code text NOT NULL,
  house_code text NOT NULL CHECK (house_code IN ('AR', 'FU', 'CH', 'NM', 'BK')),
  mfg_date date NOT NULL,
  shift_code text NOT NULL CHECK (shift_code ~ '^[A-Z]$'),
  seq integer NOT NULL CHECK (seq BETWEEN 1 AND 9999),
  job_id uuid NOT NULL REFERENCES public.production_jobs (id) ON DELETE RESTRICT,
  sku_id uuid REFERENCES public.products (id) ON DELETE RESTRICT,
  parent_batch_id uuid REFERENCES public.production_batches_v1 (id) ON DELETE RESTRICT,
  base_batch_id uuid REFERENCES public.production_batches_v1 (id) ON DELETE RESTRICT,
  suffix_kind text CHECK (suffix_kind IN ('R', 'S')),
  suffix_no integer CHECK (suffix_no > 0),
  client_request_id text NOT NULL CHECK (btrim(client_request_id) <> ''),
  minted_by uuid NOT NULL REFERENCES public.users (id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT production_batches_v1_code_unique UNIQUE (batch_code),
  CONSTRAINT production_batches_v1_request_unique UNIQUE (client_request_id),
  CONSTRAINT production_batches_v1_suffix_unique UNIQUE (base_batch_id, suffix_kind, suffix_no),
  CONSTRAINT production_batches_v1_lineage_shape CHECK (
    num_nulls(parent_batch_id, base_batch_id, suffix_kind, suffix_no) IN (0, 4)
  )
);
CREATE UNIQUE INDEX IF NOT EXISTS production_batches_v1_base_sequence_unique
  ON public.production_batches_v1 (house_code, mfg_date, shift_code, seq) WHERE parent_batch_id IS NULL;
CREATE INDEX IF NOT EXISTS production_batches_v1_job_idx ON public.production_batches_v1 (job_id);
CREATE INDEX IF NOT EXISTS production_batches_v1_parent_idx ON public.production_batches_v1 (parent_batch_id);

ALTER TABLE public.production_shift_windows_v1 ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.production_festival_days_v1 ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.production_batch_policy_v1 ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.production_batch_sequences_v1 ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.production_batches_v1 ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.production_shift_windows_v1, public.production_batch_policy_v1,
  public.production_batch_sequences_v1, public.production_batches_v1, public.production_festival_days_v1
  FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.production_shift_windows_v1, public.production_batches_v1, public.production_festival_days_v1 TO authenticated, service_role;

CREATE POLICY production_shift_windows_v1_staff_read ON public.production_shift_windows_v1
  FOR SELECT TO authenticated USING (public.is_internal_staff(auth.uid()));
CREATE POLICY production_festival_days_v1_staff_read ON public.production_festival_days_v1
  FOR SELECT TO authenticated USING (public.is_internal_staff(auth.uid()));
CREATE POLICY production_batches_v1_staff_read ON public.production_batches_v1
  FOR SELECT TO authenticated USING (public.is_internal_staff(auth.uid()));

CREATE OR REPLACE FUNCTION public.prevent_production_batch_mutation_v1()
RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  RAISE EXCEPTION 'Production batch records are append-only';
END;
$$;
CREATE TRIGGER production_batches_v1_append_only
  BEFORE UPDATE OR DELETE ON public.production_batches_v1
  FOR EACH ROW EXECUTE FUNCTION public.prevent_production_batch_mutation_v1();

CREATE OR REPLACE FUNCTION public.production_house_code_v1(p_canonical_department text)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
  SELECT CASE p_canonical_department
    WHEN 'ARABIC_SWEETS' THEN 'AR'
    WHEN 'FUSION_SWEETS' THEN 'FU'
    WHEN 'CHOCOLATES_CONFECTIONERY' THEN 'CH'
    WHEN 'SEASONED_NUTS_MIXES' THEN 'NM'
    WHEN 'BAKERY' THEN 'BK'
  END;
$$;

-- Returns the shift's start date in IST, or NULL when p_at is outside the shift window and its
-- grace period. A time in the grace period is dated like the same time p_grace_minutes earlier.
CREATE OR REPLACE FUNCTION public.production_shift_date_v1(
  p_at timestamptz, p_starts time, p_ends time, p_grace_minutes integer
)
RETURNS date LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
  SELECT w.shift_date
  FROM (VALUES (0, p_at), (1, p_at - make_interval(mins => p_grace_minutes))) AS c (preference, at)
  CROSS JOIN LATERAL (
    SELECT (c.at AT TIME ZONE 'Asia/Kolkata')::date AS d, (c.at AT TIME ZONE 'Asia/Kolkata')::time AS t
  ) AS l
  CROSS JOIN LATERAL (
    SELECT CASE
      WHEN p_starts < p_ends AND l.t >= p_starts AND l.t < p_ends THEN l.d
      WHEN p_starts > p_ends AND l.t >= p_starts THEN l.d
      WHEN p_starts > p_ends AND l.t < p_ends THEN l.d - 1
    END AS shift_date
  ) AS w
  WHERE w.shift_date IS NOT NULL
  ORDER BY c.preference
  LIMIT 1;
$$;

-- Same authority rule as record_production_output: own department, or a production-wide role.
CREATE OR REPLACE FUNCTION public.assert_production_batch_authority_v1(p_job_department text)
RETURNS uuid LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
BEGIN
  SELECT role INTO v_actor_role FROM public.users WHERE id = v_actor_id;
  IF v_actor_id IS NULL OR NOT public.is_internal_staff(v_actor_id) THEN
    RAISE EXCEPTION 'Not authorised' USING ERRCODE = '42501';
  END IF;
  IF public.role_canonical_department(v_actor_role) IS DISTINCT FROM p_job_department
     AND upper(coalesce(v_actor_role, '')) NOT IN ('SUPER_ADMIN', 'ADMIN', 'OPERATIONS_MANAGER', 'PRODUCTION_MANAGER') THEN
    RAISE EXCEPTION 'Actor is not authorised for department %', p_job_department USING ERRCODE = '42501';
  END IF;
  RETURN v_actor_id;
END;
$$;

-- Opens (p_is_festival true) or closes the festival-only shift for one date.
CREATE OR REPLACE FUNCTION public.set_production_festival_day_v1(p_date date, p_is_festival boolean)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
BEGIN
  SELECT role INTO v_actor_role FROM public.users WHERE id = v_actor_id;
  IF v_actor_id IS NULL OR NOT public.is_internal_staff(v_actor_id)
     OR upper(coalesce(v_actor_role, '')) NOT IN ('SUPER_ADMIN', 'ADMIN', 'OPERATIONS_MANAGER', 'PRODUCTION_MANAGER') THEN
    RAISE EXCEPTION 'Not authorised' USING ERRCODE = '42501';
  END IF;
  IF p_date IS NULL OR p_is_festival IS NULL THEN
    RAISE EXCEPTION 'A date and a festival flag are required';
  END IF;
  IF p_is_festival THEN
    INSERT INTO public.production_festival_days_v1 (festival_date, added_by)
    VALUES (p_date, v_actor_id) ON CONFLICT (festival_date) DO NOTHING;
  ELSE
    DELETE FROM public.production_festival_days_v1 WHERE festival_date = p_date;
  END IF;
END;
$$;

-- There is deliberately no batch-code parameter: the client cannot supply one.
CREATE OR REPLACE FUNCTION public.mint_production_batch_v1(
  p_job_id uuid,
  p_shift_code text,
  p_client_request_id text
)
RETURNS public.production_batches_v1
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_actor_id uuid;
  v_job public.production_jobs%ROWTYPE;
  v_window public.production_shift_windows_v1%ROWTYPE;
  v_batch public.production_batches_v1%ROWTYPE;
  v_house text;
  v_date date;
  v_seq integer;
  v_department text;
BEGIN
  IF nullif(btrim(p_client_request_id), '') IS NULL THEN
    RAISE EXCEPTION 'A client_request_id is required';
  END IF;

  -- Authority is checked before the row lock so an unauthorised caller never queues on it, and
  -- again under the lock because the job's department can change between the two reads.
  SELECT canonical_department INTO v_department FROM public.production_jobs WHERE id = p_job_id;
  PERFORM public.assert_production_batch_authority_v1(v_department);
  SELECT * INTO v_job FROM public.production_jobs WHERE id = p_job_id FOR UPDATE;
  v_actor_id := public.assert_production_batch_authority_v1(v_job.canonical_department);
  IF v_job.id IS NULL THEN RAISE EXCEPTION 'Production job not found'; END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('production-batch-request:' || p_client_request_id, 0));
  SELECT * INTO v_batch FROM public.production_batches_v1 WHERE client_request_id = p_client_request_id;
  IF FOUND THEN
    IF v_batch.job_id = p_job_id AND v_batch.shift_code = p_shift_code
       AND v_batch.parent_batch_id IS NULL AND v_batch.minted_by = v_actor_id THEN
      RETURN v_batch;
    END IF;
    RAISE EXCEPTION 'client_request_id was already used with different input' USING ERRCODE = '22023';
  END IF;

  IF v_job.status NOT IN ('accepted', 'in_production') THEN
    RAISE EXCEPTION 'Job must be accepted or in production to mint a batch';
  END IF;
  v_house := public.production_house_code_v1(v_job.canonical_department);
  IF v_house IS NULL THEN
    RAISE EXCEPTION 'No batch house code for department %', v_job.canonical_department;
  END IF;
  SELECT * INTO v_window FROM public.production_shift_windows_v1 WHERE shift_code = p_shift_code;
  IF NOT FOUND THEN RAISE EXCEPTION 'Shift % is not configured', p_shift_code; END IF;
  v_date := public.production_shift_date_v1(
    clock_timestamp(), v_window.starts_at, v_window.ends_at, v_window.grace_minutes);
  IF v_date IS NULL THEN RAISE EXCEPTION 'Shift % is not active now', p_shift_code; END IF;
  IF v_window.festival_only
     AND NOT EXISTS (SELECT 1 FROM public.production_festival_days_v1 WHERE festival_date = v_date) THEN
    RAISE EXCEPTION 'Shift % runs on festival days only; % is not marked as one', p_shift_code, v_date;
  END IF;

  INSERT INTO public.production_batch_sequences_v1 AS s (house_code, mfg_date, shift_code, last_seq)
  VALUES (v_house, v_date, p_shift_code, 1)
  ON CONFLICT (house_code, mfg_date, shift_code)
    DO UPDATE SET last_seq = s.last_seq + 1 WHERE s.last_seq < 9999
  RETURNING s.last_seq INTO v_seq;
  IF v_seq IS NULL THEN
    RAISE EXCEPTION 'Batch sequence exhausted for % % shift %', v_house, v_date, p_shift_code;
  END IF;

  INSERT INTO public.production_batches_v1 (
    batch_code, house_code, mfg_date, shift_code, seq, job_id, sku_id, client_request_id, minted_by
  ) VALUES (
    format('OAS-%s-%s-%s-%s', v_house, to_char(v_date, 'YYMMDD'), p_shift_code, lpad(v_seq::text, 4, '0')),
    v_house, v_date, p_shift_code, v_seq, v_job.id, v_job.product_id, p_client_request_id, v_actor_id
  )
  RETURNING * INTO v_batch;
  RETURN v_batch;
END;
$$;

CREATE OR REPLACE FUNCTION public.mint_production_batch_child_v1(
  p_parent_batch_id uuid,
  p_kind text,
  p_client_request_id text
)
RETURNS public.production_batches_v1
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_actor_id uuid;
  v_parent public.production_batches_v1%ROWTYPE;
  v_base public.production_batches_v1%ROWTYPE;
  v_batch public.production_batches_v1%ROWTYPE;
  v_department text;
  v_no integer;
BEGIN
  IF nullif(btrim(p_client_request_id), '') IS NULL THEN
    RAISE EXCEPTION 'A client_request_id is required';
  END IF;
  IF p_kind IS NULL OR p_kind NOT IN ('R', 'S') THEN
    RAISE EXCEPTION 'Child batch kind must be R (rework) or S (split)';
  END IF;

  SELECT * INTO v_parent FROM public.production_batches_v1 WHERE id = p_parent_batch_id;
  SELECT canonical_department INTO v_department FROM public.production_jobs WHERE id = v_parent.job_id;
  PERFORM public.assert_production_batch_authority_v1(v_department);
  SELECT canonical_department INTO v_department FROM public.production_jobs WHERE id = v_parent.job_id FOR UPDATE;
  v_actor_id := public.assert_production_batch_authority_v1(v_department);
  IF v_parent.id IS NULL THEN RAISE EXCEPTION 'Parent batch not found'; END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('production-batch-request:' || p_client_request_id, 0));
  SELECT * INTO v_batch FROM public.production_batches_v1 WHERE client_request_id = p_client_request_id;
  IF FOUND THEN
    IF v_batch.parent_batch_id = p_parent_batch_id AND v_batch.suffix_kind = p_kind
       AND v_batch.minted_by = v_actor_id THEN
      RETURN v_batch;
    END IF;
    RAISE EXCEPTION 'client_request_id was already used with different input' USING ERRCODE = '22023';
  END IF;

  -- Serialise suffix allocation on the base batch (no row is changed, so an advisory lock is used).
  PERFORM pg_advisory_xact_lock(
    hashtextextended('production-batch-base:' || coalesce(v_parent.base_batch_id, v_parent.id)::text, 0));
  SELECT * INTO v_base FROM public.production_batches_v1 WHERE id = coalesce(v_parent.base_batch_id, v_parent.id);
  SELECT coalesce(max(suffix_no), 0) + 1 INTO v_no
    FROM public.production_batches_v1 WHERE base_batch_id = v_base.id AND suffix_kind = p_kind;

  INSERT INTO public.production_batches_v1 (
    batch_code, house_code, mfg_date, shift_code, seq, job_id, sku_id,
    parent_batch_id, base_batch_id, suffix_kind, suffix_no, client_request_id, minted_by
  ) VALUES (
    v_base.batch_code || '-' || p_kind || v_no,
    v_base.house_code, v_base.mfg_date, v_base.shift_code, v_base.seq, v_parent.job_id, v_parent.sku_id,
    v_parent.id, v_base.id, p_kind, v_no, p_client_request_id, v_actor_id
  )
  RETURNING * INTO v_batch;
  RETURN v_batch;
END;
$$;

CREATE OR REPLACE FUNCTION public.enforce_minted_batch_code_v1()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_job_id uuid;
BEGIN
  IF NEW.batch_number IS NULL THEN RETURN NEW; END IF;
  IF TG_OP = 'UPDATE' AND NEW.batch_number IS NOT DISTINCT FROM OLD.batch_number THEN RETURN NEW; END IF;

  IF NEW.batch_number !~* '^\s*OAS-'
     AND NOT (SELECT require_minted_codes FROM public.production_batch_policy_v1 WHERE singleton) THEN
    RETURN NEW;
  END IF;

  IF TG_TABLE_NAME = 'production_jobs' THEN v_job_id := NEW.id; ELSE v_job_id := NEW.job_id; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.production_batches_v1 WHERE batch_code = NEW.batch_number AND job_id = v_job_id
  ) THEN
    RAISE EXCEPTION 'Batch code was not minted by Core for this job' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER production_jobs_minted_batch_code
  BEFORE INSERT OR UPDATE OF batch_number ON public.production_jobs
  FOR EACH ROW EXECUTE FUNCTION public.enforce_minted_batch_code_v1();
CREATE TRIGGER production_job_outputs_minted_batch_code
  BEFORE INSERT OR UPDATE OF batch_number ON public.production_job_outputs
  FOR EACH ROW EXECUTE FUNCTION public.enforce_minted_batch_code_v1();

REVOKE ALL ON FUNCTION public.prevent_production_batch_mutation_v1() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.enforce_minted_batch_code_v1() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.assert_production_batch_authority_v1(text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.production_house_code_v1(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.production_shift_date_v1(timestamptz, time, time, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.production_house_code_v1(text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.production_shift_date_v1(timestamptz, time, time, integer) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.set_production_festival_day_v1(date, boolean) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.set_production_festival_day_v1(date, boolean) TO authenticated;
REVOKE ALL ON FUNCTION public.mint_production_batch_v1(uuid, text, text) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.mint_production_batch_child_v1(uuid, text, text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.mint_production_batch_v1(uuid, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.mint_production_batch_child_v1(uuid, text, text) TO authenticated;
