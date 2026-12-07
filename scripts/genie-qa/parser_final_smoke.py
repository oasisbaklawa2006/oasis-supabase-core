"""QA v12 inventory and the one-time six-slot database fence."""
from contextlib import closing
import hashlib
import json
from pathlib import Path

import negative_http_transport as neg
import parser_followup_catalog as catalog
import parser_held_replacement as replacement

RUN = "7d0e61c9-9158-47fb-b15b-3556b76f35e2"
DEPLOYMENT_RUN = "47752309957"
DEPLOYMENT_SHA = "56cf0b09cbb05b4fbb9a732d44144feb797ccce8"
BUNDLE = "9f763fdcd26506534211c7be6b09940a67a63531ceb883006091c4fdb964e6e1"
PIN = f"{replacement.BASE_PARSER[0]}:12:{BUNDLE}"
SOURCE_SHA = "37b9e8bdec934d9d7b7326d1627df4148e362bd1b1632b7142956d4565d4ca9c"
AFTER_CATALOG = "ec5346086bf3a2ed4b9dc1c37d997a5ff51d38c8c5e1bd4961f88a496406c3f2"
LEDGER = """SELECT coalesce(jsonb_agg(to_jsonb(w)),'[]'::jsonb)
FROM genie_qa_parser_budget.final_smoke_window w"""
EXISTS = "SELECT (to_regclass('genie_qa_parser_budget.final_smoke_window') IS NOT NULL)::text"


def selected(env):
    return env.get("QA_SMOKE_RUN_ID") == RUN


def source_sql():
    raw = Path(__file__).with_name("parser_final_smoke_candidate.sql").read_bytes()
    neg.require(hashlib.sha256(raw).hexdigest() == SOURCE_SHA
                and raw.startswith(b"-- One protected QA-only attempt. The empty table remains as a replay fence.\nBEGIN;\n")
                and raw.endswith(b"COMMIT;\n"), "QA_FINAL_SMOKE_SOURCE_DRIFT")
    return raw.decode().split("BEGIN;\n", 1)[1].removesuffix("COMMIT;\n")


def cursor_read(cur, sql):
    from psycopg2.extensions import new_type, register_type

    neg.require(sql in (catalog.CATALOG, replacement.previous.HISTORY, replacement.DIAGNOSTIC_HISTORY, LEDGER),
                "QA_FINAL_SMOKE_QUERY_DENIED")
    # Preserve the server's JSON text for hashes without changing the caller's
    # JSON decoder or composing any SQL around the fixed census statements.
    with cur.connection.cursor() as reader:
        register_type(new_type((114, 3802), "QA_FINAL_JSON_TEXT", lambda value, _: value), reader)
        reader.execute(sql)
        return (reader.fetchone()[0] + "\n").encode()


def check_after(raw):
    neg.require(hashlib.sha256(raw).hexdigest() == AFTER_CATALOG, "QA_FINAL_SMOKE_CATALOG_DRIFT")


def install(cur):
    # Execute with the exact previously attested QA catalog and all three spent
    # rows. DDL and the one seed commit together. Never recreate an empty fence.
    replacement.histories(lambda sql: cursor_read(cur, sql))
    replacement.previous.catalog(cursor_read(cur, catalog.CATALOG), after=True)
    cur.execute("SELECT set_config('genie_qa.final_smoke_target', %s, true)", (neg.REF,))
    cur.execute(source_sql())
    check_after(cursor_read(cur, catalog.CATALOG))


def inventory(rows, recycles):
    neg.require(type(recycles) is int and recycles in (0, 1, 2), "QA_FINAL_SMOKE_RECYCLE_INVALID")
    neg.require(all(type(row.get("version")) is int for row in rows.values()),
                "QA_FINAL_SMOKE_VERSION_INVALID")
    base = {slug: {**row, "version": row["version"] - recycles} for slug, row in rows.items()}
    return [{**row, "version": row["version"] + recycles}
            for row in replacement.replacement_inventory(base, after=True, bundle_sha=BUNDLE)]


def verify_credential(approval, tag):
    neg.require((approval, tag) ==
                (replacement.previous.PROVIDER_REFERENCE, replacement.previous.TAG),
                "QA_FINAL_SMOKE_CREDENTIAL_DRIFT")


def closed_inventory(rows):
    # No guess about how many operations occurred. The new counter must
    # match exactly one of the three audited snapshots, across all functions.
    version = rows.get("ai-order-parse", {}).get("version")
    neg.require(type(version) is int, "QA_FINAL_SMOKE_VERSION_INVALID")
    return inventory(rows, version - replacement.NEXT_VERSION)


def ledger(db_env):
    if neg.db(EXISTS, db_env) == b"false\n":
        return []
    check_after(neg.db(catalog.CATALOG, db_env))
    rows = json.loads(neg.db(LEDGER, db_env))
    neg.require(isinstance(rows, list) and len(rows) <= 1
                and (not rows or rows[0]["run_id"] == RUN), "QA_FINAL_SMOKE_FOREIGN_LEDGER")
    return rows


def close(db_env, run, connect):
    neg.require(run == RUN, "QA_FINAL_SMOKE_FOREIGN_LEDGER")
    if neg.db(EXISTS, db_env) == b"false\n":
        replacement.preservation(db_env)
        return
    with closing(connect(db_env)) as conn, conn, conn.cursor() as cur:
        check_after(cursor_read(cur, catalog.CATALOG))
        replacement.histories(lambda sql: cursor_read(cur, sql))
        cur.execute("DELETE FROM genie_qa_parser_budget.final_smoke_window WHERE singleton AND run_id=%s", (run,))
        neg.require(json.loads(cursor_read(cur, LEDGER)) == [], "QA_FINAL_SMOKE_LEDGER_REMAINS")
    neg.require(ledger(db_env) == [], "QA_FINAL_SMOKE_LEDGER_REMAINS")
    print("QA_FINAL_SMOKE_ZERO_TEMPORARY_BUDGET_ROWS", flush=True)
