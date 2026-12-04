-- QA-only candidate; NOT a canonical migration or authorization to execute.
BEGIN;
CREATE SCHEMA genie_qa_budget_private AUTHORIZATION postgres;
REVOKE ALL ON SCHEMA genie_qa_budget_private FROM PUBLIC, anon, authenticated, service_role;
CREATE TABLE genie_qa_budget_private.run (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    run_id uuid NOT NULL UNIQUE,
    expires_at timestamptz NOT NULL,
    buyer_a uuid NOT NULL,
    buyer_b uuid NOT NULL,
    company_a uuid NOT NULL,
    company_b uuid NOT NULL,
    CHECK (buyer_a <> buyer_b AND company_a <> company_b)
);
CREATE TABLE genie_qa_budget_private.slot (
    run_id uuid NOT NULL REFERENCES genie_qa_budget_private.run(run_id),
    slot_no smallint NOT NULL CHECK (slot_no BETWEEN 1 AND 6),
    buyer_id uuid NOT NULL,
    company_id uuid NOT NULL,
    payload_sha256 text NOT NULL CHECK (payload_sha256 ~ '^[0-9a-f]{64}$'),
    reserved_at timestamptz,
    PRIMARY KEY (run_id, slot_no),
    UNIQUE (run_id, buyer_id, payload_sha256)
);
REVOKE ALL ON ALL TABLES IN SCHEMA genie_qa_budget_private FROM PUBLIC, anon, authenticated, service_role;
ALTER TABLE genie_qa_budget_private.run ENABLE ROW LEVEL SECURITY;
ALTER TABLE genie_qa_budget_private.slot ENABLE ROW LEVEL SECURITY;
CREATE FUNCTION public.reserve_genie_qa_parser_attempts_v1(
    p_run_id uuid, p_user_id uuid, p_company_id uuid,
    p_payload_sha256 text, p_expires_at timestamptz
) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE changed integer;
BEGIN
    IF p_payload_sha256 IS NULL OR p_payload_sha256 !~ '^[0-9a-f]{64}$' THEN
        RETURN false;
    END IF;
    UPDATE genie_qa_budget_private.slot AS s
       SET reserved_at = pg_catalog.clock_timestamp()
      FROM genie_qa_budget_private.run AS r
     WHERE r.run_id = p_run_id
       AND r.expires_at = p_expires_at
       AND r.expires_at > pg_catalog.clock_timestamp()
       AND r.expires_at <= pg_catalog.clock_timestamp() + interval '1 hour'
       AND s.run_id = r.run_id AND s.buyer_id = p_user_id
       AND s.company_id = p_company_id AND s.payload_sha256 = p_payload_sha256
       AND s.reserved_at IS NULL
       AND (SELECT count(*) FROM genie_qa_budget_private.slot AS all_s
             WHERE all_s.run_id = r.run_id) = 6
       AND NOT EXISTS (
           SELECT 1 FROM genie_qa_budget_private.slot AS bound
            WHERE bound.run_id = r.run_id
              AND (bound.buyer_id <> CASE WHEN bound.slot_no = 2 THEN r.buyer_b ELSE r.buyer_a END
                OR bound.company_id <> CASE WHEN bound.slot_no = 2 THEN r.company_b ELSE r.company_a END)
       );
    GET DIAGNOSTICS changed = ROW_COUNT;
    RETURN changed = 1;
END;
$$;
ALTER FUNCTION public.reserve_genie_qa_parser_attempts_v1(uuid, uuid, uuid, text, timestamptz) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.reserve_genie_qa_parser_attempts_v1(uuid, uuid, uuid, text, timestamptz) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.reserve_genie_qa_parser_attempts_v1(uuid, uuid, uuid, text, timestamptz) TO service_role;
COMMIT;
