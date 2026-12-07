"""Real disposable PostgreSQL proof only; no hosted DSN or provider access."""
import concurrent.futures
import hashlib
from pathlib import Path
import psycopg2
import parser_audio_diagnostic_contract as c
import parser_followup_catalog as catalog
import parser_followup_contract as old

ROOT = Path(__file__).resolve().parents[2]
A = "00000000-0000-4000-8000-000000000002"
B = "00000000-0000-4000-8000-000000000003"
CB = "a6150000-0000-4000-8000-000000000002"


def connect():
    return psycopg2.connect(dbname="genie_qa_audio_offline",user="postgres",host="/var/run/postgresql")


def deny(cur,sql,args=None):
    cur.execute("SAVEPOINT denial")
    try:
        cur.execute(sql,args)
    except psycopg2.Error:
        cur.execute("ROLLBACK TO SAVEPOINT denial")
    else:
        raise AssertionError("forbidden local operation succeeded")
    cur.execute("RELEASE SAVEPOINT denial")


def reserve(run=c.RUN,buyer=A,company=c.COMPANY,digest=c.fixture.REQUEST_SHA):
    with connect() as conn,conn.cursor() as cur:
        cur.execute("SET ROLE service_role")
        cur.execute("SELECT public.genie_qa_reserve_parser_request_v1(%s,%s,%s,%s,"
                    "(SELECT expires_at FROM genie_qa_parser_budget.audio_diagnostic))",(run,buyer,company,digest))
        return cur.fetchone()[0]


def main():
    with connect() as conn,conn.cursor() as cur:
        cur.execute((ROOT/"scripts/genie-qa/parser_budget_candidate.sql").read_text())
        conn.commit()
        cur.execute("""INSERT INTO genie_qa_parser_budget.run_window
            (run_id,issued_at,expires_at,buyer_a,buyer_b,company_a,company_b,text_sha,png_sha,pdf_sha,wav_sha,xlsx_sha,reserved_mask)
            VALUES(%s,clock_timestamp()-interval '2 hours',clock_timestamp()-interval '90 minutes',%s,%s,%s,%s,
              repeat('a',64),repeat('b',64),repeat('c',64),repeat('d',64),repeat('e',64),31)""",(old.LEGACY_RUN,A,B,c.COMPANY,CB))
        cur.execute((ROOT/"scripts/genie-qa/parser_followup_candidate.sql").read_text())
        conn.commit()
        cur.execute("""INSERT INTO genie_qa_parser_budget.followup_window
            (run_id,issued_at,expires_at,buyer_a,buyer_b,company_a,company_b,text_sha,png_sha,pdf_sha,wav_sha,xlsx_sha,reserved_mask)
            VALUES(%s,clock_timestamp()-interval '1 hour',clock_timestamp()-interval '30 minutes',%s,%s,%s,%s,
              repeat('a',64),repeat('b',64),repeat('c',64),repeat('d',64),repeat('e',64),31)""",(old.FOLLOWUP_RUN,A,B,c.COMPANY,CB))
        cur.execute("SELECT to_jsonb(w)::text FROM genie_qa_parser_budget.run_window w UNION ALL SELECT to_jsonb(w)::text FROM genie_qa_parser_budget.followup_window w")
        histories = cur.fetchall()
        cur.execute(catalog.CATALOG)
        c.catalog((cur.fetchone()[0]+"\n").encode())
        cur.execute(c.candidate_sql())
        cur.execute(catalog.CATALOG)
        raw = (cur.fetchone()[0]+"\n").encode()
        print("AUDIO_LOCAL_AFTER_CATALOG="+hashlib.sha256(raw).hexdigest(),flush=True)
        c.catalog(raw,True)
        for sql in ("UPDATE genie_qa_parser_budget.run_window SET reserved_mask=63",
                    "UPDATE genie_qa_parser_budget.followup_window SET reserved_mask=63",
                    "DELETE FROM genie_qa_parser_budget.run_window","DELETE FROM genie_qa_parser_budget.followup_window",
                    "TRUNCATE genie_qa_parser_budget.run_window","TRUNCATE genie_qa_parser_budget.followup_window"):
            deny(cur,sql)
        cur.execute("""INSERT INTO genie_qa_parser_budget.audio_diagnostic
            (run_id,github_run_id,issued_at,expires_at,buyer,company,request_sha)
            VALUES(%s,987,clock_timestamp()-interval '1 minute',clock_timestamp()+interval '5 minutes',%s,%s,%s)""",(c.RUN,A,c.COMPANY,c.fixture.REQUEST_SHA))
        for sql in ("UPDATE genie_qa_parser_budget.audio_diagnostic SET expires_at=expires_at+interval '1 minute'",
                    "UPDATE genie_qa_parser_budget.audio_diagnostic SET buyer=company",
                    "DELETE FROM genie_qa_parser_budget.audio_diagnostic","TRUNCATE genie_qa_parser_budget.audio_diagnostic",
                    "INSERT INTO genie_qa_parser_budget.audio_diagnostic SELECT * FROM genie_qa_parser_budget.audio_diagnostic"):
            deny(cur,sql)
        for role in ("SET ROLE anon","SET ROLE authenticated"):
            cur.execute(role)
            deny(cur,"SELECT * FROM genie_qa_parser_budget.audio_diagnostic")
            deny(cur,"SELECT public.genie_qa_reserve_parser_request_v1(NULL,NULL,NULL,NULL,NULL)")
            cur.execute("RESET ROLE")
        cur.execute("SET ROLE service_role")
        for sql in ("INSERT INTO genie_qa_parser_budget.audio_diagnostic DEFAULT VALUES",
                    "UPDATE genie_qa_parser_budget.audio_diagnostic SET buyer=company",
                    "UPDATE genie_qa_parser_budget.followup_window SET reserved_mask=63"):
            deny(cur,sql)
        cur.execute("RESET ROLE")
        conn.commit()
        for kwargs in ({"run":old.LEGACY_RUN},{"run":old.FOLLOWUP_RUN},{"buyer":B},{"company":CB},
                       {"digest":"a"*64},{"buyer":None},{"buyer":c.POLICY_SENTINEL}):
            assert reserve(**kwargs) is False
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            winners = list(pool.map(lambda _:reserve(),range(2)))
        assert sorted(winners)==[False,True]
        assert reserve() is False
        cur.execute("SELECT reserved FROM genie_qa_parser_budget.audio_diagnostic")
        assert cur.fetchone()==(True,)
        deny(cur,"UPDATE genie_qa_parser_budget.audio_diagnostic SET reserved=false")
        deny(cur,"UPDATE genie_qa_parser_budget.audio_diagnostic SET reserved=true")
        cur.execute("SELECT to_jsonb(w)::text FROM genie_qa_parser_budget.run_window w UNION ALL SELECT to_jsonb(w)::text FROM genie_qa_parser_budget.followup_window w")
        assert cur.fetchall()==histories
        for drift in ("ALTER TABLE genie_qa_parser_budget.audio_diagnostic DISABLE ROW LEVEL SECURITY",
                      "DROP TRIGGER freeze_completed_followup ON genie_qa_parser_budget.followup_window",
                      "GRANT INSERT ON genie_qa_parser_budget.audio_diagnostic TO service_role"):
            cur.execute("SAVEPOINT drift")
            cur.execute(drift)
            cur.execute(catalog.CATALOG)
            from negative_http_transport import Denied
            try:
                c.catalog((cur.fetchone()[0]+"\n").encode(),True)
            except Denied:
                pass
            else:
                raise AssertionError("catalog drift accepted")
            cur.execute("ROLLBACK TO SAVEPOINT drift")
            cur.execute("RELEASE SAVEPOINT drift")
    print("QA_AUDIO_LOCAL_HISTORY_ROLE_SINGLE_CASE_CONCURRENCY_PASS",flush=True)


if __name__=="__main__":
    main()
