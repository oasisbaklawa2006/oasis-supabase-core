-- One protected QA-only attempt. The empty table remains as a replay fence.
BEGIN;
DO $guard$
BEGIN
  IF current_user <> 'postgres' OR
     current_setting('genie_qa.five_slot_smoke_target',true) IS DISTINCT FROM 'skhpmltfjgqitntkmclb'
  THEN RAISE EXCEPTION 'Protected QA final smoke transaction required'; END IF;
END
$guard$;
CREATE TABLE genie_qa_parser_budget.five_slot_smoke_window (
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
  xlsx_sha text NOT NULL CHECK (xlsx_sha ~ '^[0-9a-f]{64}$'),
  reserved_mask integer NOT NULL DEFAULT 0 CHECK (reserved_mask BETWEEN 0 AND 47 AND (reserved_mask & 16)=0),
  CHECK (run_id='0e6a8350-3304-40fd-bda6-3fbe50a37725'::uuid),
  CHECK (company_a='a6150000-0000-4000-8000-000000000001'::uuid AND company_b='a6150000-0000-4000-8000-000000000002'::uuid),
  CHECK (buyer_a <> buyer_b AND company_a <> company_b),
  CHECK (expires_at > issued_at AND expires_at <= issued_at + interval '23 minutes'),
  CHECK (text_sha NOT IN (png_sha,pdf_sha,xlsx_sha)
    AND png_sha NOT IN (pdf_sha,xlsx_sha)
    AND pdf_sha <> xlsx_sha)
);
ALTER TABLE genie_qa_parser_budget.five_slot_smoke_window ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON genie_qa_parser_budget.five_slot_smoke_window FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, UPDATE (reserved_mask) ON genie_qa_parser_budget.five_slot_smoke_window TO service_role;
CREATE POLICY five_slot_smoke_server_only ON genie_qa_parser_budget.five_slot_smoke_window
  FOR ALL TO service_role USING (true) WITH CHECK (true);
CREATE FUNCTION genie_qa_parser_budget.protect_five_slot_smoke_mask()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $body$
BEGIN
  IF (to_jsonb(NEW)-'reserved_mask') IS DISTINCT FROM (to_jsonb(OLD)-'reserved_mask')
     OR (OLD.reserved_mask | NEW.reserved_mask) <> NEW.reserved_mask
     OR (OLD.reserved_mask # NEW.reserved_mask) NOT IN (1,2,4,8,32)
  THEN RAISE EXCEPTION 'Final QA reservation must consume one unused slot'; END IF;
  RETURN NEW;
END;
$body$;
REVOKE ALL ON FUNCTION genie_qa_parser_budget.protect_five_slot_smoke_mask()
FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION genie_qa_parser_budget.protect_five_slot_smoke_mask() TO service_role;
CREATE TRIGGER protect_five_slot_smoke_mask BEFORE UPDATE ON genie_qa_parser_budget.five_slot_smoke_window
FOR EACH ROW EXECUTE FUNCTION genie_qa_parser_budget.protect_five_slot_smoke_mask();
CREATE OR REPLACE FUNCTION public.genie_qa_reserve_parser_request_v1(
  p_run_id uuid,p_user_id uuid,p_company_id uuid,p_request_sha256 text,p_expires_at timestamptz
) RETURNS boolean LANGUAGE plpgsql SECURITY INVOKER SET search_path='' SET lock_timeout='2s'
AS $body$
DECLARE
  w genie_qa_parser_budget.audio_diagnostic%ROWTYPE;
  final_window genie_qa_parser_budget.final_smoke_window%ROWTYPE;
  v17_window genie_qa_parser_budget.final_smoke_v17_window%ROWTYPE;
  five_window genie_qa_parser_budget.five_slot_smoke_window%ROWTYPE;
  slot integer;
  fresh genie_qa_parser_budget.audio_final_diagnostic%ROWTYPE;
  v19 genie_qa_parser_budget.audio_v19_diagnostic%ROWTYPE;
BEGIN
  IF current_user<>'service_role' THEN RETURN false; END IF;
  IF p_run_id IS NULL OR p_user_id IS NULL OR p_company_id IS NULL
     OR p_request_sha256 IS NULL OR p_expires_at IS NULL THEN RETURN false; END IF;
  IF NOT EXISTS(SELECT 1 FROM genie_qa_parser_budget.run_window WHERE singleton
      AND run_id='602d0f91-66c8-412f-8518-3bd3edf47694'::uuid AND reserved_mask=31
      AND expires_at<clock_timestamp())
     OR NOT EXISTS(SELECT 1 FROM genie_qa_parser_budget.followup_window WHERE singleton
      AND run_id='c5c119ed-6986-4ce9-965d-a664a3a23c99'::uuid AND reserved_mask=31
      AND expires_at<clock_timestamp()) THEN RETURN false; END IF;
  IF p_run_id='7d0e61c9-9158-47fb-b15b-3556b76f35e2'::uuid THEN
    SELECT * INTO final_window FROM genie_qa_parser_budget.final_smoke_window
      WHERE singleton AND run_id=p_run_id FOR UPDATE;
    IF NOT FOUND OR p_expires_at<>final_window.expires_at
       OR clock_timestamp()<final_window.issued_at OR clock_timestamp()>=final_window.expires_at
    THEN RETURN false; END IF;
    slot := CASE
      WHEN p_user_id=final_window.buyer_a AND p_company_id=final_window.company_a THEN
        CASE p_request_sha256 WHEN final_window.text_sha THEN 1
          WHEN final_window.png_sha THEN 4 WHEN final_window.pdf_sha THEN 8
          WHEN final_window.wav_sha THEN 16 WHEN final_window.xlsx_sha THEN 32 ELSE 0 END
      WHEN p_user_id=final_window.buyer_b AND p_company_id=final_window.company_b
        AND p_request_sha256=final_window.text_sha THEN 2
      ELSE 0 END;
    IF slot=0 OR (final_window.reserved_mask & slot)<>0 THEN RETURN false; END IF;
    UPDATE genie_qa_parser_budget.final_smoke_window
      SET reserved_mask=final_window.reserved_mask | slot
      WHERE singleton AND run_id=p_run_id AND expires_at>clock_timestamp();
    RETURN FOUND;
  END IF;
  IF p_run_id='5915b360-7f66-4d61-a87d-9c0da66b7682'::uuid THEN
    SELECT * INTO v17_window FROM genie_qa_parser_budget.final_smoke_v17_window
      WHERE singleton AND run_id=p_run_id FOR UPDATE;
    IF NOT FOUND OR p_expires_at<>v17_window.expires_at
       OR clock_timestamp()<v17_window.issued_at OR clock_timestamp()>=v17_window.expires_at
    THEN RETURN false; END IF;
    slot := CASE
      WHEN p_user_id=v17_window.buyer_a AND p_company_id=v17_window.company_a THEN
        CASE p_request_sha256 WHEN v17_window.text_sha THEN 1
          WHEN v17_window.png_sha THEN 4 WHEN v17_window.pdf_sha THEN 8
          WHEN v17_window.wav_sha THEN 16 WHEN v17_window.xlsx_sha THEN 32 ELSE 0 END
      WHEN p_user_id=v17_window.buyer_b AND p_company_id=v17_window.company_b
        AND p_request_sha256=v17_window.text_sha THEN 2
      ELSE 0 END;
    IF slot=0 OR (v17_window.reserved_mask & slot)<>0 THEN RETURN false; END IF;
    UPDATE genie_qa_parser_budget.final_smoke_v17_window
      SET reserved_mask=v17_window.reserved_mask | slot
      WHERE singleton AND run_id=p_run_id AND expires_at>clock_timestamp();
    RETURN FOUND;
  END IF;
  IF p_run_id='0e6a8350-3304-40fd-bda6-3fbe50a37725'::uuid THEN
    SELECT * INTO five_window FROM genie_qa_parser_budget.five_slot_smoke_window
      WHERE singleton AND run_id=p_run_id FOR UPDATE;
    IF NOT FOUND OR p_expires_at<>five_window.expires_at
       OR clock_timestamp()<five_window.issued_at OR clock_timestamp()>=five_window.expires_at
    THEN RETURN false; END IF;
    slot := CASE
      WHEN p_user_id=five_window.buyer_a AND p_company_id=five_window.company_a THEN
        CASE p_request_sha256 WHEN five_window.text_sha THEN 1
          WHEN five_window.png_sha THEN 4 WHEN five_window.pdf_sha THEN 8
          WHEN five_window.xlsx_sha THEN 32 ELSE 0 END
      WHEN p_user_id=five_window.buyer_b AND p_company_id=five_window.company_b
        AND p_request_sha256=five_window.text_sha THEN 2
      ELSE 0 END;
    IF slot=0 OR (five_window.reserved_mask & slot)<>0 THEN RETURN false; END IF;
    UPDATE genie_qa_parser_budget.five_slot_smoke_window
      SET reserved_mask=five_window.reserved_mask | slot
      WHERE singleton AND run_id=p_run_id AND expires_at>clock_timestamp();
    RETURN FOUND;
  END IF;
  IF p_run_id='cb9d670c-aedd-4bb7-a90c-6350fb5d8d06'::uuid THEN
    SELECT * INTO fresh FROM genie_qa_parser_budget.audio_final_diagnostic
      WHERE singleton AND run_id=p_run_id FOR UPDATE;
    IF NOT FOUND OR fresh.reserved OR fresh.buyer<>p_user_id OR fresh.company<>p_company_id
       OR fresh.request_sha<>p_request_sha256 OR fresh.expires_at<>p_expires_at
       OR clock_timestamp()<fresh.issued_at OR clock_timestamp()>=fresh.expires_at THEN RETURN false; END IF;
    UPDATE genie_qa_parser_budget.audio_final_diagnostic SET reserved=true
      WHERE singleton AND run_id=p_run_id AND NOT reserved AND expires_at>clock_timestamp();
    RETURN FOUND;
  END IF;
  IF p_run_id='babc9a40-4fe5-4582-b7b7-5193f3cc5abf'::uuid THEN
    SELECT * INTO v19 FROM genie_qa_parser_budget.audio_v19_diagnostic
      WHERE singleton AND run_id=p_run_id FOR UPDATE;
    IF NOT FOUND OR v19.reserved OR v19.buyer<>p_user_id OR v19.company<>p_company_id
       OR v19.request_sha<>p_request_sha256 OR v19.expires_at<>p_expires_at
       OR clock_timestamp()<v19.issued_at OR clock_timestamp()>=v19.expires_at THEN RETURN false; END IF;
    UPDATE genie_qa_parser_budget.audio_v19_diagnostic SET reserved=true
      WHERE singleton AND run_id=p_run_id AND NOT reserved AND expires_at>clock_timestamp();
    RETURN FOUND;
  END IF;
  SELECT * INTO w FROM genie_qa_parser_budget.audio_diagnostic
    WHERE singleton AND run_id=p_run_id FOR UPDATE;
  IF NOT FOUND OR w.reserved OR w.buyer<>p_user_id OR w.company<>p_company_id
     OR w.request_sha<>p_request_sha256 OR w.expires_at<>p_expires_at
     OR clock_timestamp()<w.issued_at OR clock_timestamp()>=w.expires_at THEN RETURN false; END IF;
  UPDATE genie_qa_parser_budget.audio_diagnostic SET reserved=true
    WHERE singleton AND run_id=p_run_id AND NOT reserved AND expires_at>clock_timestamp();
  RETURN FOUND;
END;
$body$;
REVOKE ALL ON FUNCTION public.genie_qa_reserve_parser_request_v1(uuid,uuid,uuid,text,timestamptz)
FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.genie_qa_reserve_parser_request_v1(uuid,uuid,uuid,text,timestamptz) TO service_role;
COMMIT;
