#!/usr/bin/env bash
# Disposable runner PostgreSQL only; no hosted credentials or provider access.
set -euo pipefail
test "${GITHUB_ACTIONS:-}" = true
test "${GITHUB_REPOSITORY:-}" = oasisbaklawa2006/oasis-supabase-core
test "${GITHUB_EVENT_NAME:-}" = pull_request
unset PGHOST PGPORT PGUSER PGPASSWORD PGDATABASE PGSERVICE PGSERVICEFILE PGOPTIONS
db=genie_qa_followup_offline
sudo -u postgres createdb "$db"
trap 'sudo -u postgres dropdb "$db"' EXIT
sudo -u postgres psql -X -v ON_ERROR_STOP=1 -d "$db" <<'SQL'
CREATE ROLE anon NOLOGIN;
CREATE ROLE authenticated NOLOGIN;
CREATE ROLE service_role NOLOGIN;
SQL
local_src=$(mktemp -d)
chmod 755 "$local_src"
trap 'rm -rf "$local_src"; sudo -u postgres dropdb "$db"' EXIT
mkdir -p "$local_src/scripts/genie-qa"
cp scripts/genie-qa/{test_parser_followup_local.py,parser_followup_contract.py,parser_followup_catalog.py,parser_budget_candidate.sql,parser_followup_candidate.sql,negative_http_transport.py,verify_qa_target.py} "$local_src/scripts/genie-qa/"
sudo -u postgres /usr/bin/python3 "$local_src/scripts/genie-qa/test_parser_followup_local.py"
