#!/usr/bin/env bash
# Disposable runner-local PostgreSQL only. Never accept connection inputs.
set -euo pipefail
unset PGHOST PGPORT PGUSER PGPASSWORD PGDATABASE PGSERVICE PGSERVICEFILE PGOPTIONS PGSSLMODE PGURI || true
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
db=genie_qa_budget_ci
psql_local() { sudo -u postgres psql -X -q -v ON_ERROR_STOP=1 -d "$db" "$@"; }
sudo systemctl start postgresql
sudo -u postgres createdb "$db"
trap 'sudo -u postgres dropdb --if-exists "$db"' EXIT
psql_local <<'SQL'
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role NOLOGIN; END IF;
END $$;
SQL
psql_local < "$root/scripts/genie-qa/parser_budget_candidate.sql"
psql_local <<'SQL'
INSERT INTO genie_qa_budget_private.run (run_id,expires_at,buyer_a,buyer_b,company_a,company_b)
VALUES ('00000000-0000-4000-8000-000000000001',clock_timestamp()+interval '30 minutes',
'00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000003',
'00000000-0000-4000-8000-000000000004','00000000-0000-4000-8000-000000000005');
INSERT INTO genie_qa_budget_private.slot (run_id,slot_no,buyer_id,company_id,payload_sha256)
SELECT r.run_id, n, CASE WHEN n=2 THEN r.buyer_b ELSE r.buyer_a END,
CASE WHEN n=2 THEN r.company_b ELSE r.company_a END, lpad(n::text,64,'0')
FROM genie_qa_budget_private.run r CROSS JOIN generate_series(1,6) n;
DO $$ BEGIN
  IF has_function_privilege('anon','public.reserve_genie_qa_parser_attempts_v1(uuid,uuid,uuid,text,timestamptz)','EXECUTE')
  OR has_function_privilege('authenticated','public.reserve_genie_qa_parser_attempts_v1(uuid,uuid,uuid,text,timestamptz)','EXECUTE')
  OR NOT has_function_privilege('service_role','public.reserve_genie_qa_parser_attempts_v1(uuid,uuid,uuid,text,timestamptz)','EXECUTE')
  OR has_schema_privilege('service_role','genie_qa_budget_private','USAGE')
  OR has_table_privilege('service_role','genie_qa_budget_private.slot','UPDATE')
  THEN RAISE EXCEPTION 'budget ACL incorrect'; END IF;
END $$;
SQL
expiry="$(psql_local -Atc 'SELECT expires_at FROM genie_qa_budget_private.run')"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"; sudo -u postgres dropdb --if-exists "$db"' EXIT
reserve() {
  local n="$1" buyer="$2" company="$3" run="${4:-00000000-0000-4000-8000-000000000001}" exp="${5:-$expiry}"
  psql_local -At -v "run=$run" -v "buyer=$buyer" -v "company=$company" -v "expiry=$exp" -v "slot=$n" <<'SQL'
SET ROLE service_role;
SELECT public.reserve_genie_qa_parser_attempts_v1(:'run'::uuid, :'buyer'::uuid, :'company'::uuid, lpad(:'slot',64,'0'), :'expiry'::timestamptz);
SQL
}
a=00000000-0000-4000-8000-000000000002
b=00000000-0000-4000-8000-000000000003
ca=00000000-0000-4000-8000-000000000004
cb=00000000-0000-4000-8000-000000000005
test "$(reserve 1 "$a" "$cb")" = f
test "$(reserve 1 "$b" "$cb")" = f
test "$(reserve 7 "$a" "$ca")" = f
test "$(reserve 1 "$a" "$ca" "$b")" = f
test "$(reserve 1 "$a" "$ca" 00000000-0000-4000-8000-000000000001 '2000-01-01T00:00:00Z')" = f
pids=()
for i in $(seq 1 12); do reserve 1 "$a" "$ca" > "$tmp/$i" & pids+=("$!"); done
for pid in "${pids[@]}"; do wait "$pid"; done
test "$(grep -hxc t "$tmp"/* | awk '{s+=$1} END {print s}')" = 1
test "$(grep -hxc f "$tmp"/* | awk '{s+=$1} END {print s}')" = 11
test "$(reserve 1 "$a" "$ca")" = f
test "$(reserve 2 "$b" "$cb")" = t
for i in 3 4 5 6; do test "$(reserve "$i" "$a" "$ca")" = t; done
test "$(psql_local -Atc 'SELECT count(*) FROM genie_qa_budget_private.slot WHERE reserved_at IS NOT NULL')" = 6
test "$(reserve 6 "$a" "$ca")" = f
psql_local -c "UPDATE genie_qa_budget_private.slot SET reserved_at=NULL WHERE slot_no=6; UPDATE genie_qa_budget_private.run SET expires_at=clock_timestamp()-interval '1 second';"
expiry="$(psql_local -Atc 'SELECT expires_at FROM genie_qa_budget_private.run')"
test "$(reserve 6 "$a" "$ca")" = f
echo 'QA_BUDGET_SQL_CONCURRENCY_AND_ACL_PASS'
