"""QA v12 inventory and the one-time six-slot database fence."""
from contextlib import closing
import hashlib
import json
import os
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
V17_RUN = "5915b360-7f66-4d61-a87d-9c0da66b7682"
V17_SOURCE_SHA = "1ef15d112828637b79a073b61b000f983d746a61788a9c2f671f80ef028367f3"
V17_AFTER_CATALOG = "92b6559d23304dd9093b70e475eb0f71babd5fe9c0da1439fae55b248223d6ea"
V17_LEDGER = """SELECT coalesce(jsonb_agg(to_jsonb(w)),'[]'::jsonb)
FROM genie_qa_parser_budget.final_smoke_v17_window w"""
V17_EXISTS = "SELECT (to_regclass('genie_qa_parser_budget.final_smoke_v17_window') IS NOT NULL)::text"


FIVE_RUN = "0e6a8350-3304-40fd-bda6-3fbe50a37725"
FIVE_AUTH = "AUTHORIZE-GENIE-QA-FIVE-SLOT-SMOKE"
FIVE_PIN = f"{replacement.BASE_PARSER[0]}:19:{replacement.V19_BUNDLE}"
FIVE_SOURCE_SHA = "5ca63b81bc21dd6f19a4d1d44be16b7d56dddc488e6c03aaefc0ee5a2a15d2d1"
FIVE_AFTER_CATALOG = "3c114083e537ffcfb430467628acf1d288067165784273277c2b3fa82aeb0eed"
FIVE_LEDGER = """SELECT coalesce(jsonb_agg(to_jsonb(w)),'[]'::jsonb)
FROM genie_qa_parser_budget.five_slot_smoke_window w"""
FIVE_EXISTS = "SELECT (to_regclass('genie_qa_parser_budget.five_slot_smoke_window') IS NOT NULL)::text"


def five(env):
    return env.get("QA_SMOKE_RUN_ID") == FIVE_RUN


def v17(env):
    return env.get("QA_SMOKE_RUN_ID") == V17_RUN


def pin(env):
    if five(env):
        return FIVE_PIN
    return env.get("QA_ATTESTED_V17_PARSER_BUNDLE", "") if v17(env) else PIN


def bundle(env):
    return pin(env).rsplit(":", 1)[-1]


def ledger_query():
    if five(os.environ):
        return FIVE_LEDGER
    return V17_LEDGER if v17(os.environ) else LEDGER


def exists_query():
    if five(os.environ):
        return FIVE_EXISTS
    return V17_EXISTS if v17(os.environ) else EXISTS


def selected(env):
    return env.get("QA_SMOKE_RUN_ID") in (RUN, V17_RUN, FIVE_RUN)


def source_sql():
    fresh = v17(os.environ)
    filename = "parser_final_smoke_v17_candidate.sql" if fresh else "parser_final_smoke_candidate.sql"
    expected = V17_SOURCE_SHA if fresh else SOURCE_SHA
    if five(os.environ):
        filename = "parser_five_slot_smoke_candidate.sql"
        expected = FIVE_SOURCE_SHA
    raw = Path(__file__).with_name(filename).read_bytes()
    neg.require(hashlib.sha256(raw).hexdigest() == expected
                and raw.startswith(b"-- One protected QA-only attempt. The empty table remains as a replay fence.\nBEGIN;\n")
                and raw.endswith(b"COMMIT;\n"), "QA_FINAL_SMOKE_SOURCE_DRIFT")
    return raw.decode().split("BEGIN;\n", 1)[1].removesuffix("COMMIT;\n")


def cursor_read(cur, sql):
    from psycopg2.extensions import new_type, register_type

    neg.require(sql in (catalog.CATALOG, replacement.previous.HISTORY, replacement.DIAGNOSTIC_HISTORY, LEDGER,
                        replacement.V16_SPENT_WAV, V17_LEDGER, replacement.V19_DIAGNOSTIC_LEDGER, FIVE_LEDGER),
                "QA_FINAL_SMOKE_QUERY_DENIED")
    # Preserve the server's JSON text for hashes without changing the caller's
    # JSON decoder or composing any SQL around the fixed census statements.
    with cur.connection.cursor() as reader:
        register_type(new_type((114, 3802), "QA_FINAL_JSON_TEXT", lambda value, _: value), reader)
        reader.execute(sql)
        return (reader.fetchone()[0] + "\n").encode()


def check_after(raw):
    expected = V17_AFTER_CATALOG if v17(os.environ) else AFTER_CATALOG
    if five(os.environ):
        expected = FIVE_AFTER_CATALOG
    neg.require(hashlib.sha256(raw).hexdigest() == expected, "QA_FINAL_SMOKE_CATALOG_DRIFT")


def install(cur):
    # Execute with the exact previously attested QA catalog and all three spent
    # rows. DDL and the one seed commit together. Never recreate an empty fence.
    read = lambda sql: cursor_read(cur, sql)
    if five(os.environ):
        replacement.v19_preservation(read)
        cur.execute("SELECT set_config('genie_qa.five_slot_smoke_target', %s, true)", (neg.REF,))
    elif v17(os.environ):
        replacement.v16_preservation(read)
        cur.execute("SELECT set_config('genie_qa.final_smoke_v17_target', %s, true)", (neg.REF,))
    else:
        replacement.histories(read)
        replacement.previous.catalog(read(catalog.CATALOG), after=True)
        cur.execute("SELECT set_config('genie_qa.final_smoke_target', %s, true)", (neg.REF,))
    cur.execute(source_sql())
    check_after(cursor_read(cur, catalog.CATALOG))


def inventory(rows, recycles):
    neg.require(type(recycles) is int and recycles in (0, 1, 2), "QA_FINAL_SMOKE_RECYCLE_INVALID")
    neg.require(all(type(row.get("version")) is int for row in rows.values()),
                "QA_FINAL_SMOKE_VERSION_INVALID")
    if five(os.environ):
        return replacement.v19_inventory(rows, recycles)
    base = {slug: {**row, "version": row["version"] - recycles} for slug, row in rows.items()}
    if v17(os.environ):
        inventory = replacement.v16_inventory(base, after=True, bundle_sha=bundle(os.environ))
    else:
        inventory = replacement.replacement_inventory(base, after=True, bundle_sha=BUNDLE)
    return [{**row, "version": row["version"] + recycles} for row in inventory]


def verify_credential(approval, tag):
    neg.require((approval, tag) ==
                (replacement.previous.PROVIDER_REFERENCE, replacement.previous.TAG),
                "QA_FINAL_SMOKE_CREDENTIAL_DRIFT")


def closed_inventory(rows):
    # No guess about how many operations occurred. The new counter must
    # match exactly one of the three audited snapshots, across all functions.
    version = rows.get("ai-order-parse", {}).get("version")
    neg.require(type(version) is int, "QA_FINAL_SMOKE_VERSION_INVALID")
    if five(os.environ):
        return inventory(rows, version - 19)
    return inventory(rows, version - (17 if v17(os.environ) else replacement.NEXT_VERSION))


def ledger(db_env):
    if neg.db(exists_query(), db_env) == b"false\n":
        return []
    check_after(neg.db(catalog.CATALOG, db_env))
    rows = json.loads(neg.db(ledger_query(), db_env))
    expected_run = FIVE_RUN if five(os.environ) else (V17_RUN if v17(os.environ) else RUN)
    neg.require(isinstance(rows, list) and len(rows) <= 1
                and (not rows or rows[0]["run_id"] == expected_run), "QA_FINAL_SMOKE_FOREIGN_LEDGER")
    return rows


def close(db_env, run, connect):
    fresh = v17(os.environ)
    new_lane = five(os.environ)
    neg.require(run == (FIVE_RUN if new_lane else (V17_RUN if fresh else RUN)), "QA_FINAL_SMOKE_FOREIGN_LEDGER")
    if neg.db(exists_query(), db_env) == b"false\n":
        if new_lane:
            replacement.v19_preservation(lambda sql: neg.db(sql, db_env))
        elif fresh:
            replacement.v16_preservation(lambda sql: neg.db(sql, db_env))
        else:
            replacement.preservation(db_env)
        return
    with closing(connect(db_env)) as conn, conn, conn.cursor() as cur:
        check_after(cursor_read(cur, catalog.CATALOG))
        if new_lane:
            replacement.v19_histories(lambda sql: cursor_read(cur, sql))
            cur.execute("DELETE FROM genie_qa_parser_budget.five_slot_smoke_window WHERE singleton AND run_id=%s", (run,))
        elif fresh:
            replacement.v16_histories(lambda sql: cursor_read(cur, sql))
            cur.execute("DELETE FROM genie_qa_parser_budget.final_smoke_v17_window WHERE singleton AND run_id=%s", (run,))
        else:
            replacement.histories(lambda sql: cursor_read(cur, sql))
            cur.execute("DELETE FROM genie_qa_parser_budget.final_smoke_window WHERE singleton AND run_id=%s", (run,))
        neg.require(json.loads(cursor_read(cur, ledger_query())) == [], "QA_FINAL_SMOKE_LEDGER_REMAINS")
    neg.require(ledger(db_env) == [], "QA_FINAL_SMOKE_LEDGER_REMAINS")
    print("QA_FINAL_SMOKE_ZERO_TEMPORARY_BUDGET_ROWS", flush=True)
