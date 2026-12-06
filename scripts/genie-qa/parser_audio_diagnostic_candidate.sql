BEGIN;
CREATE TABLE genie_qa_parser_budget.audio_diagnostic (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  run_id uuid NOT NULL UNIQUE CHECK (run_id='f1c90625-0153-4e59-a896-5d3cc2a5112d'::uuid),
  github_run_id bigint NOT NULL CHECK (github_run_id>0),
  issued_at timestamptz NOT NULL,
  expires_at timestamptz NOT NULL,
  buyer uuid NOT NULL,
  company uuid NOT NULL CHECK (company='a6150000-0000-4000-8000-000000000001'::uuid),
  request_sha text NOT NULL CHECK (request_sha='6c2444ff8e12c5b3bb9a2788b0f6f4821660f6cad57571ef946e8a06ee7b0567'),
  reserved boolean NOT NULL DEFAULT false,
  CHECK (expires_at>issued_at AND expires_at<=issued_at+interval '20 minutes')
);
ALTER TABLE genie_qa_parser_budget.audio_diagnostic ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON genie_qa_parser_budget.audio_diagnostic FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT,UPDATE(reserved) ON genie_qa_parser_budget.audio_diagnostic TO service_role;
CREATE POLICY diagnostic_server_only ON genie_qa_parser_budget.audio_diagnostic
FOR ALL TO service_role USING(true) WITH CHECK(true);
CREATE FUNCTION genie_qa_parser_budget.protect_audio_diagnostic()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path=''
AS $body$
BEGIN
  IF TG_TABLE_SCHEMA<>'genie_qa_parser_budget' OR TG_TABLE_NAME<>'audio_diagnostic' OR TG_OP<>'UPDATE'
  THEN RAISE EXCEPTION 'Diagnostic evidence is immutable'; END IF;
  IF (to_jsonb(NEW)-'reserved') IS DISTINCT FROM (to_jsonb(OLD)-'reserved')
     OR OLD.reserved OR NOT NEW.reserved
  THEN RAISE EXCEPTION 'Diagnostic reservation is one use'; END IF;
  RETURN NEW;
END;
$body$;
REVOKE ALL ON FUNCTION genie_qa_parser_budget.protect_audio_diagnostic() FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION genie_qa_parser_budget.protect_audio_diagnostic() TO service_role;
REVOKE UPDATE(reserved_mask) ON genie_qa_parser_budget.followup_window FROM service_role;
CREATE TRIGGER freeze_completed_followup BEFORE UPDATE OR DELETE ON genie_qa_parser_budget.followup_window
FOR EACH ROW EXECUTE FUNCTION genie_qa_parser_budget.protect_audio_diagnostic();
CREATE TRIGGER protect_audio_row BEFORE UPDATE OR DELETE ON genie_qa_parser_budget.audio_diagnostic
FOR EACH ROW EXECUTE FUNCTION genie_qa_parser_budget.protect_audio_diagnostic();
CREATE TRIGGER protect_audio_truncate BEFORE TRUNCATE ON genie_qa_parser_budget.audio_diagnostic
FOR EACH STATEMENT EXECUTE FUNCTION genie_qa_parser_budget.protect_audio_diagnostic();
CREATE OR REPLACE FUNCTION public.genie_qa_reserve_parser_request_v1(
  p_run_id uuid,p_user_id uuid,p_company_id uuid,p_request_sha256 text,p_expires_at timestamptz
) RETURNS boolean LANGUAGE plpgsql SECURITY INVOKER SET search_path='' SET lock_timeout='2s'
AS $body$
DECLARE
  w genie_qa_parser_budget.audio_diagnostic%ROWTYPE;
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
