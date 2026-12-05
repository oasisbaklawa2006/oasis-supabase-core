"""Disposable local PostgreSQL proof only: no DSN, provider or hosted endpoint."""
import concurrent.futures
import hashlib
from pathlib import Path

import psycopg2
import parser_followup_catalog as catalog
import parser_followup_contract as contract

ROOT = Path(__file__).resolve().parents[2]
DB = "genie_qa_followup_offline"
A = "00000000-0000-4000-8000-000000000002"
B = "00000000-0000-4000-8000-000000000003"
CA = "a6150000-0000-4000-8000-000000000001"
CB = "a6150000-0000-4000-8000-000000000002"


def connect():
    return psycopg2.connect(dbname=DB, user="postgres", host="/var/run/postgresql")


def must_deny(cur, statement, args=None):
    cur.execute("SAVEPOINT denial")
    try:
        cur.execute(statement, args)
    except psycopg2.Error:
        cur.execute("ROLLBACK TO SAVEPOINT denial")
    else:
        raise AssertionError("local authority accepted forbidden operation")
    cur.execute("RELEASE SAVEPOINT denial")


def reserve(user, company, digest, run=contract.FOLLOWUP_RUN):
    with connect() as conn, conn.cursor() as cur:
        cur.execute("SET ROLE service_role")
        cur.execute("SELECT public.genie_qa_reserve_parser_request_v1(%s,%s,%s,%s,"
                    "(SELECT expires_at FROM genie_qa_parser_budget.followup_window))",
                    (run, user, company, digest))
        return cur.fetchone()[0]


def main():
    with connect() as conn, conn.cursor() as cur:
        cur.execute((ROOT / "scripts/genie-qa/parser_budget_candidate.sql").read_text())
        conn.commit()
        cur.execute(catalog.CATALOG)
        before = (cur.fetchone()[0] + "\n").encode()
        print("LOCAL_BEFORE_CATALOG_SHA=" + hashlib.sha256(before).hexdigest(), flush=True)
        cur.execute("""INSERT INTO genie_qa_parser_budget.run_window
          (run_id,issued_at,expires_at,buyer_a,buyer_b,company_a,company_b,text_sha,png_sha,pdf_sha,wav_sha,xlsx_sha,reserved_mask)
          VALUES (%s,'2026-12-05T18:26:55Z','2026-12-05T18:49:53Z',%s,%s,%s,%s,
                  repeat('a',64),repeat('b',64),repeat('c',64),repeat('d',64),repeat('e',64),31)""",
                    (contract.LEGACY_RUN, A, B, CA, CB))
        cur.execute("SELECT to_jsonb(w)::text FROM genie_qa_parser_budget.run_window w")
        history = cur.fetchone()[0]
        cur.execute((ROOT / "scripts/genie-qa/parser_followup_candidate.sql").read_text())
        conn.commit()
        cur.execute(catalog.CATALOG)
        after = (cur.fetchone()[0] + "\n").encode()
        print("LOCAL_AFTER_CATALOG_SHA=" + hashlib.sha256(after).hexdigest(), flush=True)
        catalog.validate(before, "before")
        catalog.validate(after, "after")
        for drift in (
                "ALTER TABLE genie_qa_parser_budget.followup_window DISABLE ROW LEVEL SECURITY",
                "DROP TRIGGER freeze_legacy_window ON genie_qa_parser_budget.run_window",
                "DROP TRIGGER protect_followup_truncate ON genie_qa_parser_budget.followup_window",
                "GRANT INSERT ON genie_qa_parser_budget.followup_window TO service_role"):
            cur.execute("SAVEPOINT catalog_drift")
            cur.execute(drift)
            cur.execute(catalog.CATALOG)
            try:
                catalog.validate((cur.fetchone()[0] + "\n").encode(), "after")
            except Exception as exc:
                from negative_http_transport import Denied
                assert isinstance(exc, Denied)
            else:
                raise AssertionError("catalog drift was accepted")
            cur.execute("ROLLBACK TO SAVEPOINT catalog_drift")
            cur.execute("RELEASE SAVEPOINT catalog_drift")
        must_deny(cur, "UPDATE genie_qa_parser_budget.run_window SET reserved_mask=63")
        must_deny(cur, "DELETE FROM genie_qa_parser_budget.run_window")
        must_deny(cur, "TRUNCATE genie_qa_parser_budget.run_window")
        cur.execute("""INSERT INTO genie_qa_parser_budget.followup_window
          (run_id,issued_at,expires_at,buyer_a,buyer_b,company_a,company_b,text_sha,png_sha,pdf_sha,wav_sha,xlsx_sha)
          VALUES (%s,clock_timestamp()-interval '1 minute',clock_timestamp()+interval '5 minutes',%s,%s,%s,%s,
                  repeat('a',64),repeat('b',64),repeat('c',64),repeat('d',64),repeat('e',64))""",
                    (contract.FOLLOWUP_RUN, A, B, CA, CB))
        must_deny(cur, "UPDATE genie_qa_parser_budget.followup_window SET expires_at=expires_at+interval '1 minute'")
        must_deny(cur, "DELETE FROM genie_qa_parser_budget.followup_window")
        must_deny(cur, "TRUNCATE genie_qa_parser_budget.followup_window")
        must_deny(cur, "INSERT INTO genie_qa_parser_budget.followup_window SELECT * FROM genie_qa_parser_budget.run_window")
        for statement in ("SET ROLE anon", "SET ROLE authenticated"):
            cur.execute(statement)
            must_deny(cur, "SELECT * FROM genie_qa_parser_budget.followup_window")
            cur.execute("RESET ROLE")
        cur.execute("SET ROLE service_role")
        must_deny(cur, "UPDATE genie_qa_parser_budget.run_window SET reserved_mask=63")
        must_deny(cur, "UPDATE genie_qa_parser_budget.followup_window SET expires_at=expires_at")
        must_deny(cur, "DELETE FROM genie_qa_parser_budget.followup_window")
        cur.execute("RESET ROLE")
        conn.commit()
        assert reserve(A, CA, 'e' * 64, contract.LEGACY_RUN) is False
        assert reserve(B, CB, 'b' * 64) is False
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            winners = list(pool.map(lambda _: reserve(A, CA, 'a' * 64), range(2)))
        assert sorted(winners) == [False, True]
        assert reserve(A, CA, 'a' * 64) is False
        assert reserve(B, CB, 'a' * 64) is True
        for letter in 'bcde':
            assert reserve(A, CA, letter * 64) is True
        cur.execute("SELECT reserved_mask FROM genie_qa_parser_budget.followup_window")
        assert cur.fetchone() == (63,)
        must_deny(cur, "UPDATE genie_qa_parser_budget.followup_window SET reserved_mask=0")
        cur.execute("SELECT to_jsonb(w)::text FROM genie_qa_parser_budget.run_window w")
        assert cur.fetchone() == (history,)
    print("QA_FOLLOWUP_LOCAL_CATALOG_ROLE_HISTORY_CONCURRENCY_PASS", flush=True)


if __name__ == "__main__":
    main()
