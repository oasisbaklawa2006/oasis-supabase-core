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


def final_v12(cur, conn):
    import parser_final_smoke as final

    ddl = final.source_sql()
    deny(cur, ddl)
    cur.execute("SELECT set_config('genie_qa.final_smoke_target','skhpmltfjgqitntkmclb',true)")
    cur.execute(ddl)
    raw = final.cursor_read(cur, catalog.CATALOG)
    print("FINAL_SMOKE_LOCAL_CATALOG=" + hashlib.sha256(raw).hexdigest(), flush=True)
    final.check_after(raw)
    cur.execute("""INSERT INTO genie_qa_parser_budget.final_smoke_window
        (run_id,issued_at,expires_at,buyer_a,buyer_b,company_a,company_b,text_sha,png_sha,pdf_sha,wav_sha,xlsx_sha)
        VALUES(%s,clock_timestamp(),clock_timestamp()+interval '20 minutes',%s,%s,%s,%s,
               repeat('a',64),repeat('b',64),repeat('c',64),repeat('d',64),repeat('e',64))""",
                (final.RUN, A, B, c.COMPANY, CB))
    cur.execute("SELECT expires_at FROM genie_qa_parser_budget.final_smoke_window")
    expiry = cur.fetchone()[0]
    conn.commit()

    def probe(buyer, company, letter, run=final.RUN, expires=expiry):
        with connect() as probe_conn, probe_conn.cursor() as probe_cur:
            probe_cur.execute("SET ROLE service_role")
            probe_cur.execute("SELECT public.genie_qa_reserve_parser_request_v1(%s,%s,%s,%s,%s)",
                              (run, buyer, company, letter * 64, expires))
            return probe_cur.fetchone()[0]

    for args in ((A, CB, "a"), (B, CB, "d"), (B, c.COMPANY, "a"), (A, c.COMPANY, "f"),
                 (A, c.COMPANY, "a", old.FOLLOWUP_RUN), (A, c.COMPANY, "a", final.RUN, None)):
        assert probe(*args) is False
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(lambda _: probe(A, c.COMPANY, "a"), range(2)))
    assert sorted(results) == [False, True]
    for buyer, company, letter in ((B, CB, "a"), *((A, c.COMPANY, key) for key in "bcde")):
        assert probe(buyer, company, letter) is True
        assert probe(buyer, company, letter) is False
    cur.execute("SET ROLE service_role")
    deny(cur, "DELETE FROM genie_qa_parser_budget.final_smoke_window")
    deny(cur, "UPDATE genie_qa_parser_budget.final_smoke_window SET reserved_mask=0")
    cur.execute("RESET ROLE")
    cur.execute("SET ROLE authenticated")
    deny(cur, "SELECT * FROM genie_qa_parser_budget.final_smoke_window")
    deny(cur, "SELECT public.genie_qa_reserve_parser_request_v1(NULL,NULL,NULL,NULL,NULL)")
    cur.execute("RESET ROLE")
    cur.execute("SELECT reserved_mask FROM genie_qa_parser_budget.final_smoke_window")
    assert cur.fetchone() == (63,)
    cur.execute("DELETE FROM genie_qa_parser_budget.final_smoke_window WHERE run_id=%s", (final.RUN,))
    assert cur.rowcount == 1
    cur.execute("SELECT set_config('genie_qa.final_smoke_target','skhpmltfjgqitntkmclb',true)")
    deny(cur, ddl)
    conn.commit()
    assert probe(A, c.COMPANY, "a") is False
    assert final.cursor_read(cur, final.LEDGER) == b"[]\n"
    print("QA_V12_LOCAL_SIX_SLOTS_REPLAY_ROLE_ZERO_ROWS_PASS", flush=True)


def exact_v17(cur):
    path = ROOT / "scripts/genie-qa/parser_final_smoke_v17_candidate.sql"
    sql = path.read_text().split("BEGIN;\n", 1)[1].removesuffix("COMMIT;\n")
    deny(cur, sql)
    cur.execute("SELECT set_config('genie_qa.final_smoke_v17_target','skhpmltfjgqitntkmclb',true)")
    cur.execute(sql)
    cur.execute(catalog.CATALOG)
    raw = (cur.fetchone()[0] + "\n").encode()
    from parser_final_smoke import V17_AFTER_CATALOG
    assert hashlib.sha256(raw).hexdigest() == V17_AFTER_CATALOG
    run = "5915b360-7f66-4d61-a87d-9c0da66b7682"
    cur.execute("""INSERT INTO genie_qa_parser_budget.final_smoke_v17_window
        (run_id,issued_at,expires_at,buyer_a,buyer_b,company_a,company_b,text_sha,png_sha,pdf_sha,wav_sha,xlsx_sha)
        VALUES(%s,clock_timestamp(),clock_timestamp()+interval '20 minutes',%s,%s,%s,%s,
               repeat('a',64),repeat('b',64),repeat('c',64),repeat('d',64),repeat('e',64))""",
                (run, A, B, c.COMPANY, CB))
    cur.execute("SELECT expires_at FROM genie_qa_parser_budget.final_smoke_v17_window")
    expires = cur.fetchone()[0]
    cur.execute("SET ROLE service_role")
    rpc = "SELECT public.genie_qa_reserve_parser_request_v1(%s,%s,%s,%s,%s)"
    cur.execute(rpc, (run, B, CB, "d"*64, expires))
    assert cur.fetchone() == (False,)
    for buyer, company, letter in ((B, CB, "a"), *((A, c.COMPANY, key) for key in "abcde")):
        args = (run, buyer, company, letter*64, expires)
        cur.execute(rpc, args)
        assert cur.fetchone() == (True,)
        cur.execute(rpc, args)
        assert cur.fetchone() == (False,)
    cur.execute("SELECT reserved_mask FROM genie_qa_parser_budget.final_smoke_v17_window")
    assert cur.fetchone() == (63,)
    deny(cur, "DELETE FROM genie_qa_parser_budget.final_smoke_v17_window")
    deny(cur, "UPDATE genie_qa_parser_budget.final_smoke_v17_window SET reserved_mask=0")
    cur.execute("RESET ROLE")
    cur.execute("DELETE FROM genie_qa_parser_budget.final_smoke_v17_window WHERE run_id=%s", (run,))
    deny(cur, sql)
    cur.execute("SELECT count(*) FROM genie_qa_parser_budget.final_smoke_v17_window")
    assert cur.fetchone() == (0,)
    cur.execute("SELECT reserved FROM genie_qa_parser_budget.audio_final_diagnostic")
    assert cur.fetchone() == (True,)
    print("QA_V17_LOCAL_SIX_SLOTS_AND_NO_REPLAY_PASS", flush=True)


def exact_v19_wav(cur):
    sql = (ROOT / "scripts/genie-qa/parser_audio_v19_candidate.sql").read_text()
    sql = sql.removeprefix("BEGIN;\n").removesuffix("COMMIT;\n")
    deny(cur, sql)
    cur.execute("SELECT set_config('genie_qa.v19_wav_target','skhpmltfjgqitntkmclb',true)")
    cur.execute(sql)
    cur.execute(catalog.CATALOG)
    assert hashlib.sha256((cur.fetchone()[0]+"\n").encode()).hexdigest() == "9053268af4ed2c0dc6b2019dbfd8e9c757e8cda3c61677d0d824413056e951bb"
    cur.execute("""INSERT INTO genie_qa_parser_budget.audio_v19_diagnostic
        (run_id,github_run_id,issued_at,expires_at,buyer,company,request_sha)
        VALUES(%s,989,clock_timestamp()-interval '1 minute',clock_timestamp()+interval '5 minutes',%s,%s,%s)""",
                ("babc9a40-4fe5-4582-b7b7-5193f3cc5abf", A, c.COMPANY, c.fixture.REQUEST_SHA))
    cur.execute("SELECT expires_at FROM genie_qa_parser_budget.audio_v19_diagnostic")
    expires = cur.fetchone()[0]
    cur.execute("SET ROLE service_role")
    rpc = "SELECT public.genie_qa_reserve_parser_request_v1(%s,%s,%s,%s,%s)"
    args = ("babc9a40-4fe5-4582-b7b7-5193f3cc5abf", A, c.COMPANY, c.fixture.REQUEST_SHA, expires)
    for request, expected in (((args[0], B, *args[2:]), False), (args, True), (args, False)):
        cur.execute(rpc, request)
        assert cur.fetchone() == (expected,)
    deny(cur, "UPDATE genie_qa_parser_budget.audio_v19_diagnostic SET reserved=false")
    cur.execute("RESET ROLE")
    deny(cur, "DELETE FROM genie_qa_parser_budget.audio_v19_diagnostic")
    cur.execute("SELECT reserved FROM genie_qa_parser_budget.audio_final_diagnostic")
    assert cur.fetchone() == (True,)
    cur.execute("SELECT count(*) FROM genie_qa_parser_budget.final_smoke_v17_window")
    assert cur.fetchone() == (0,)
    print("QA_V19_WAV_ONE_SLOT_AND_SPENT_HISTORY_PASS", flush=True)


def exact_five_slots(cur):
    import parser_final_smoke as final
    from unittest.mock import patch

    run = final.FIVE_RUN
    with patch.dict("os.environ", {"QA_SMOKE_RUN_ID": run}):
        sql = final.source_sql()
    deny(cur, sql)
    cur.execute("SELECT set_config('genie_qa.five_slot_smoke_target','skhpmltfjgqitntkmclb',true)")
    cur.execute(sql)
    with patch.dict("os.environ", {"QA_SMOKE_RUN_ID": run}):
        final.check_after(final.cursor_read(cur, catalog.CATALOG))
    cur.execute("""INSERT INTO genie_qa_parser_budget.five_slot_smoke_window
        (run_id,issued_at,expires_at,buyer_a,buyer_b,company_a,company_b,text_sha,png_sha,pdf_sha,xlsx_sha)
        VALUES(%s,clock_timestamp(),clock_timestamp()+interval '20 minutes',%s,%s,%s,%s,
               repeat('a',64),repeat('b',64),repeat('c',64),repeat('e',64))
        RETURNING expires_at""", (run, A, B, c.COMPANY, CB))
    expires = cur.fetchone()[0]
    cur.execute("SET ROLE service_role")
    rpc = "SELECT public.genie_qa_reserve_parser_request_v1(%s,%s,%s,%s,%s)"
    for buyer, company, letter, expected in ((A, c.COMPANY, "d", False), (B, CB, "b", False),
                                              (B, CB, "a", True),
                                              *((A, c.COMPANY, key, True) for key in "abce")):
        args = (run, buyer, company, letter*64, expires)
        cur.execute(rpc, args)
        assert cur.fetchone() == (expected,)
        cur.execute(rpc, args)
        assert cur.fetchone() == (False,)
    cur.execute("SELECT reserved_mask FROM genie_qa_parser_budget.five_slot_smoke_window")
    assert cur.fetchone() == (47,)
    deny(cur, "DELETE FROM genie_qa_parser_budget.five_slot_smoke_window")
    deny(cur, "UPDATE genie_qa_parser_budget.five_slot_smoke_window SET reserved_mask=0")
    cur.execute("RESET ROLE")
    cur.execute("DELETE FROM genie_qa_parser_budget.five_slot_smoke_window WHERE run_id=%s", (run,))
    deny(cur, sql)
    cur.execute("SELECT reserved FROM genie_qa_parser_budget.audio_v19_diagnostic")
    assert cur.fetchone() == (True,)
    print("QA_LOCAL_FIVE_SLOTS_WAV_DENIED_AND_HISTORY_PRESERVED", flush=True)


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
        final_v12(cur, conn)
        cur.execute("SELECT to_jsonb(w)::text FROM genie_qa_parser_budget.run_window w UNION ALL SELECT to_jsonb(w)::text FROM genie_qa_parser_budget.followup_window w")
        assert cur.fetchall() == histories
        cur.execute("SELECT reserved FROM genie_qa_parser_budget.audio_diagnostic")
        assert cur.fetchone() == (True,)
        sql = (ROOT / "scripts/genie-qa/parser_audio_final_candidate.sql").read_text()
        sql = sql.removeprefix("BEGIN;\n").removesuffix("COMMIT;\n")
        deny(cur, sql)
        cur.execute("SELECT set_config('genie_qa.fresh_wav_target','skhpmltfjgqitntkmclb',true)")
        cur.execute(sql)
        cur.execute(catalog.CATALOG)
        assert hashlib.sha256((cur.fetchone()[0]+"\n").encode()).hexdigest() == "364c2535e83ffbbb4894f7ed0240a153c29498610c44cdc0ff38e636554dff1e"
        cur.execute("""INSERT INTO genie_qa_parser_budget.audio_final_diagnostic
            (run_id,github_run_id,issued_at,expires_at,buyer,company,request_sha)
            VALUES(%s,988,clock_timestamp()-interval '1 minute',clock_timestamp()+interval '5 minutes',%s,%s,%s)""",
                    ("cb9d670c-aedd-4bb7-a90c-6350fb5d8d06", A, c.COMPANY, c.fixture.REQUEST_SHA))
        cur.execute("SELECT expires_at FROM genie_qa_parser_budget.audio_final_diagnostic")
        fresh_expiry = cur.fetchone()[0]
        cur.execute("SET ROLE service_role")
        rpc = "SELECT public.genie_qa_reserve_parser_request_v1(%s,%s,%s,%s,%s)"
        args = ("cb9d670c-aedd-4bb7-a90c-6350fb5d8d06", A, c.COMPANY, c.fixture.REQUEST_SHA, fresh_expiry)
        cur.execute(rpc, (args[0], B, *args[2:]))
        assert cur.fetchone() == (False,)
        cur.execute(rpc, args)
        assert cur.fetchone() == (True,)
        cur.execute(rpc, args)
        assert cur.fetchone() == (False,)
        deny(cur, "UPDATE genie_qa_parser_budget.audio_final_diagnostic SET reserved=false")
        cur.execute("RESET ROLE")
        deny(cur, "DELETE FROM genie_qa_parser_budget.audio_final_diagnostic")
        cur.execute("SELECT reserved FROM genie_qa_parser_budget.audio_diagnostic")
        assert cur.fetchone() == (True,)
        print("QA_FRESH_WAV_SINGLE_RESERVATION_AND_SPENT_HISTORY_PASS", flush=True)
        exact_v17(cur)
        exact_v19_wav(cur)
        exact_five_slots(cur)
    print("QA_AUDIO_LOCAL_HISTORY_ROLE_SINGLE_CASE_CONCURRENCY_PASS",flush=True)


if __name__=="__main__":
    main()
