#!/usr/bin/env bash
# Ephemeral GitHub runner PostgreSQL only. No hosted DB, credentials or CLI.
set -euo pipefail
test "${GITHUB_ACTIONS:-}" = true
test "${GITHUB_REPOSITORY:-}" = oasisbaklawa2006/oasis-supabase-core
test "${GITHUB_EVENT_NAME:-}" = pull_request
unset PGHOST PGPORT PGUSER PGPASSWORD PGDATABASE PGSERVICE PGSERVICEFILE PGOPTIONS
db=genie_qa_budget_offline
pg() { sudo -u postgres psql -X -v ON_ERROR_STOP=1 -d "$db" "$@"; }
sudo -u postgres createdb "$db"
trap 'sudo -u postgres dropdb "$db"' EXIT
pg <<'SQL'
CREATE ROLE anon NOLOGIN;
CREATE ROLE authenticated NOLOGIN;
CREATE ROLE service_role NOLOGIN;
SQL
# Exercise the same fixed-literal DDL as the protected transaction, locally.
# The postgres OS user cannot traverse the runner checkout's home directory.
# Copy only reviewed Python/SQL sources and their required fixture into a
# disposable, accessible directory; no repository secrets are copied.
local_src=$(mktemp -d)
chmod 755 "$local_src"
trap 'rm -rf "$local_src"; sudo -u postgres dropdb "$db"' EXIT
mkdir -p "$local_src/scripts/genie-qa"
cp scripts/genie-qa/{parser_budget_upgrade.py,parser_release_inventory.py,parser_window.py,negative_http_transport.py,verify_qa_target.py,parser_budget_candidate.sql,forward_preservation.sql} "$local_src/scripts/genie-qa/"
sudo -u postgres /usr/bin/python3 - "$local_src/scripts/genie-qa" <<'PY'
import sys
import psycopg2
sys.path.insert(0, sys.argv[1])
import parser_budget_upgrade as u
u.source_sql()
with psycopg2.connect(dbname="genie_qa_budget_offline", user="postgres") as conn:
    with conn.cursor() as cur:
        u.execute_budget_ddl(cur)
        # Deliberately drift the actual catalog in a savepoint. Each variant
        # must be rejected by the same protected readback validator.
        def assert_rejected():
            cur.execute(u.SCHEMA_AFTER)
            try:
                u.validate_after(cur.fetchone()[0], u.source_sql()[2])
            except u.Denied as exc:
                assert str(exc) == "QA_BUDGET_SCHEMA_AUTHORITY_DRIFT"
            else:
                raise AssertionError("drifted catalog accepted")
        cur.execute("SAVEPOINT trigger_drift")
        cur.execute("DROP TRIGGER monotonic_reservation_mask ON genie_qa_parser_budget.run_window")
        cur.execute("""CREATE TRIGGER monotonic_reservation_mask BEFORE UPDATE OF reserved_mask
            ON genie_qa_parser_budget.run_window FOR EACH ROW WHEN (false)
            EXECUTE FUNCTION genie_qa_parser_budget.enforce_monotonic_mask()""")
        assert_rejected()
        cur.execute("ROLLBACK TO SAVEPOINT trigger_drift")
        cur.execute("SAVEPOINT grant_drift")
        cur.execute("REVOKE SELECT ON genie_qa_parser_budget.run_window FROM service_role")
        assert_rejected()
        cur.execute("ROLLBACK TO SAVEPOINT grant_drift")
        cur.execute(u.SCHEMA_AFTER)
        u.validate_after(cur.fetchone()[0], u.source_sql()[2])
print("QA_BUDGET_LITERAL_DDL_LOCAL_PASS")
print("QA_BUDGET_CATALOG_DRIFT_REJECTED")
PY
# Compare the actual catalog with the same validator used by protected apply.
/usr/bin/python3 - <<'PY'
import json, subprocess, sys
sys.path.insert(0, "scripts/genie-qa")
import parser_budget_upgrade as u
raw = subprocess.check_output(["sudo", "-u", "postgres", "psql", "-X", "-Atq", "-v", "ON_ERROR_STOP=1", "-d", "genie_qa_budget_offline", "-c", u.SCHEMA_AFTER])
u.validate_after(json.loads(raw), u.source_sql()[2])
print("QA_BUDGET_CATALOG_LOCAL_PASS")
PY
pg <<'SQL'
INSERT INTO genie_qa_parser_budget.run_window
(run_id,issued_at,expires_at,buyer_a,buyer_b,company_a,company_b,text_sha,png_sha,pdf_sha,wav_sha,xlsx_sha)
VALUES ('00000000-0000-4000-8000-000000000001',clock_timestamp()-interval '1 minute',
date_trunc('second',clock_timestamp())+interval '30 minutes',
'00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000003',
'00000000-0000-4000-8000-000000000004','00000000-0000-4000-8000-000000000005',
repeat('a',64),repeat('b',64),repeat('c',64),repeat('d',64),repeat('e',64));
DO $$
BEGIN
  IF has_schema_privilege('anon','genie_qa_parser_budget','USAGE')
    OR has_schema_privilege('authenticated','genie_qa_parser_budget','USAGE')
    OR has_function_privilege('anon','public.genie_qa_reserve_parser_request_v1(uuid,uuid,uuid,text,timestamptz)','EXECUTE')
    OR has_function_privilege('authenticated','public.genie_qa_reserve_parser_request_v1(uuid,uuid,uuid,text,timestamptz)','EXECUTE')
    OR has_table_privilege('service_role','genie_qa_parser_budget.run_window','INSERT,DELETE,TRUNCATE')
    OR has_column_privilege('service_role','genie_qa_parser_budget.run_window','expires_at','UPDATE')
  THEN RAISE EXCEPTION 'unexpected role grants'; END IF;
END $$;
SQL
# Preserve the retired candidate's exact run/expiry mismatch negative cases.
# All inputs are synthetic literals against the runner-local database.
test "$(pg -Atq -c "SET ROLE service_role; SELECT public.genie_qa_reserve_parser_request_v1(
    '00000000-0000-4000-8000-000000000099',
    '00000000-0000-4000-8000-000000000002',
    '00000000-0000-4000-8000-000000000004', repeat('a',64),
    (SELECT expires_at FROM genie_qa_parser_budget.run_window));")" = f
test "$(pg -Atq -c "SET ROLE service_role; SELECT public.genie_qa_reserve_parser_request_v1(
    '00000000-0000-4000-8000-000000000001',
    '00000000-0000-4000-8000-000000000002',
    '00000000-0000-4000-8000-000000000004', repeat('a',64),
    (SELECT expires_at + interval '1 second' FROM genie_qa_parser_budget.run_window));")" = f
test "$(pg -Atq -c 'SELECT reserved_mask FROM genie_qa_parser_budget.run_window')" = 0
# Both clients attempt identical slot; row lock guarantees exactly one winner.
probe() {
  pg -Atq -c "SET ROLE service_role; SELECT public.genie_qa_reserve_parser_request_v1(
    '00000000-0000-4000-8000-000000000001',
    '00000000-0000-4000-8000-00000000000$1',
    '00000000-0000-4000-8000-00000000000$2',
    repeat('$3',64),(SELECT expires_at FROM genie_qa_parser_budget.run_window));"
}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp" "$local_src"; sudo -u postgres dropdb "$db"' EXIT
probe 2 4 a > "$tmp/a" & p1=$!
probe 2 4 a > "$tmp/b" & p2=$!
wait "$p1"; wait "$p2"
test "$(cat "$tmp/a" "$tmp/b" | sort | tr -d '\n')" = ft
test "$(probe 2 5 b)" = f
test "$(probe 3 5 b)" = f
test "$(probe 2 4 f)" = f
test "$(probe 3 5 a)" = t
for digest in b c d e; do test "$(probe 2 4 "$digest")" = t; done
for digest in a b c d e; do test "$(probe 2 4 "$digest")" = f; done
test "$(probe 3 5 a)" = f
test "$(pg -Atq -c 'SELECT reserved_mask FROM genie_qa_parser_budget.run_window')" = 63
# A direct server-role UPDATE must not restore any consumed slot.
if pg -q -c "SET ROLE service_role; UPDATE genie_qa_parser_budget.run_window SET reserved_mask=0" >"$tmp/reset" 2>&1; then
  echo QA_BUDGET_RESET_UNEXPECTEDLY_ALLOWED >&2
  exit 1
fi
grep -Fq 'QA reservation must add exactly one unused slot' "$tmp/reset"
test "$(pg -Atq -c 'SELECT reserved_mask FROM genie_qa_parser_budget.run_window')" = 63
# Replace the row only as the owner of this disposable local database, to
# test expiry against an unused slot. Runtime service role cannot seed rows.
pg -q <<'SQL'
CREATE TEMP TABLE saved_window AS SELECT * FROM genie_qa_parser_budget.run_window;
DELETE FROM genie_qa_parser_budget.run_window;
UPDATE saved_window SET issued_at=clock_timestamp()-interval '2 minutes',
  expires_at=clock_timestamp()-interval '1 minute', reserved_mask=0;
INSERT INTO genie_qa_parser_budget.run_window SELECT * FROM saved_window;
SQL
test "$(probe 2 4 a)" = f
echo QA_ATOMIC_RESERVATION_LOCAL_PASS
