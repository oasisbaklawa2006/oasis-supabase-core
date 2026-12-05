-- QA-ONLY candidate. Never add to canonical migrations or run on a hosted
-- project without a separately reviewed target-bound upgrade procedure.
BEGIN;
CREATE SCHEMA genie_qa_parser_budget;
REVOKE ALL ON SCHEMA genie_qa_parser_budget FROM PUBLIC, anon, authenticated, service_role;
GRANT USAGE ON SCHEMA genie_qa_parser_budget TO service_role;

-- One immutable run, five distinct raw-body digests, six user-bound slots.
-- Only the mask can be changed by the server role; no insert/delete/refund RPC.
CREATE TABLE genie_qa_parser_budget.run_window (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  run_id uuid NOT NULL UNIQUE,
  issued_at timestamptz NOT NULL,
  expires_at timestamptz NOT NULL,
  buyer_a uuid NOT NULL,
  buyer_b uuid NOT NULL,
  company_a uuid NOT NULL,
  company_b uuid NOT NULL,
  text_sha text NOT NULL CHECK (text_sha ~ '^[0-9a-f]{64}$'),
  png_sha text NOT NULL CHECK (png_sha ~ '^[0-9a-f]{64}$'),
  pdf_sha text NOT NULL CHECK (pdf_sha ~ '^[0-9a-f]{64}$'),
  wav_sha text NOT NULL CHECK (wav_sha ~ '^[0-9a-f]{64}$'),
  xlsx_sha text NOT NULL CHECK (xlsx_sha ~ '^[0-9a-f]{64}$'),
  reserved_mask integer NOT NULL DEFAULT 0 CHECK (reserved_mask BETWEEN 0 AND 63),
  CHECK (buyer_a <> buyer_b AND company_a <> company_b),
  CHECK (expires_at > issued_at AND expires_at <= issued_at + interval '1 hour'),
  CHECK (text_sha NOT IN (png_sha,pdf_sha,wav_sha,xlsx_sha)
    AND png_sha NOT IN (pdf_sha,wav_sha,xlsx_sha)
    AND pdf_sha NOT IN (wav_sha,xlsx_sha) AND wav_sha <> xlsx_sha)
);
ALTER TABLE genie_qa_parser_budget.run_window ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON genie_qa_parser_budget.run_window FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, UPDATE (reserved_mask) ON genie_qa_parser_budget.run_window TO service_role;
CREATE POLICY budget_server_only ON genie_qa_parser_budget.run_window
  FOR ALL TO service_role USING (true) WITH CHECK (true);

-- The server role can reserve bits but cannot clear or reset a consumed slot.
-- No mutable counters in Edge memory are relied on for the aggregate bound.
CREATE FUNCTION genie_qa_parser_budget.enforce_monotonic_mask()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path = ''
AS $body$
BEGIN
  IF (OLD.reserved_mask | NEW.reserved_mask) <> NEW.reserved_mask
     OR (OLD.reserved_mask # NEW.reserved_mask) NOT IN (1,2,4,8,16,32)
  THEN RAISE EXCEPTION 'QA reservation must add exactly one unused slot';
  END IF;
  RETURN NEW;
END;
$body$;
REVOKE ALL ON FUNCTION genie_qa_parser_budget.enforce_monotonic_mask()
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION genie_qa_parser_budget.enforce_monotonic_mask() TO service_role;
CREATE TRIGGER monotonic_reservation_mask BEFORE UPDATE OF reserved_mask
ON genie_qa_parser_budget.run_window FOR EACH ROW
EXECUTE FUNCTION genie_qa_parser_budget.enforce_monotonic_mask();

CREATE FUNCTION public.genie_qa_reserve_parser_request_v1(
  p_run_id uuid, p_user_id uuid, p_company_id uuid,
  p_request_sha256 text, p_expires_at timestamptz
) RETURNS boolean
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
SET lock_timeout = '2s'
AS $body$
DECLARE
  w genie_qa_parser_budget.run_window%ROWTYPE;
  slot integer;
BEGIN
  IF current_user <> 'service_role' THEN RETURN false; END IF;
  IF p_run_id IS NULL OR p_user_id IS NULL OR p_company_id IS NULL
     OR p_request_sha256 IS NULL OR p_expires_at IS NULL THEN RETURN false; END IF;
  SELECT * INTO w FROM genie_qa_parser_budget.run_window
    WHERE singleton = true AND run_id = p_run_id FOR UPDATE;
  IF NOT FOUND OR w.expires_at <> p_expires_at
     OR clock_timestamp() < w.issued_at
     OR clock_timestamp() >= w.expires_at THEN RETURN false; END IF;
  IF p_user_id = w.buyer_a AND p_company_id = w.company_a THEN
    slot := CASE p_request_sha256 WHEN w.text_sha THEN 1
      WHEN w.png_sha THEN 4 WHEN w.pdf_sha THEN 8 WHEN w.wav_sha THEN 16
      WHEN w.xlsx_sha THEN 32 ELSE 0 END;
  ELSIF p_user_id = w.buyer_b AND p_company_id = w.company_b THEN
    slot := CASE p_request_sha256 WHEN w.text_sha THEN 2 ELSE 0 END;
  ELSE RETURN false;
  END IF;
  IF slot = 0 OR (w.reserved_mask & slot) <> 0 THEN RETURN false; END IF;
  UPDATE genie_qa_parser_budget.run_window SET reserved_mask = w.reserved_mask | slot
    WHERE singleton = true AND run_id = p_run_id
      AND expires_at > clock_timestamp();
  RETURN FOUND;
END;
$body$;
REVOKE ALL ON FUNCTION public.genie_qa_reserve_parser_request_v1(uuid,uuid,uuid,text,timestamptz)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.genie_qa_reserve_parser_request_v1(uuid,uuid,uuid,text,timestamptz)
  TO service_role;
COMMIT;
