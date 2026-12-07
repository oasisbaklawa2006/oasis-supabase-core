#!/usr/bin/env bash
set -euo pipefail
test "${GITHUB_ACTIONS:-}" = true
test "${GITHUB_REPOSITORY:-}" = oasisbaklawa2006/oasis-supabase-core
test "${GITHUB_EVENT_NAME:-}" = pull_request
unset PGHOST PGPORT PGUSER PGPASSWORD PGDATABASE PGSERVICE PGSERVICEFILE PGOPTIONS
db=genie_qa_audio_offline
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
mkdir -p "$local_src/scripts/genie-qa" "$local_src/docs/runbooks"
mkdir -p "$local_src/supabase/functions/ai-order-parse" "$local_src/supabase/functions/_shared"
cp supabase/functions/ai-order-parse/index.ts "$local_src/supabase/functions/ai-order-parse/"
cp supabase/functions/_shared/{genieOrderParse.ts,geminiProvider.ts,integrationRetryContract.ts} "$local_src/supabase/functions/_shared/"
cp scripts/genie-qa/{test_parser_audio_diagnostic_local.py,parser_audio_diagnostic_contract.py,parser_audio_fixture_audit.py,parser_followup_catalog.py,parser_followup_contract.py,parser_function_versions.py,parser_audio_diagnostic_candidate.sql,parser_budget_candidate.sql,parser_followup_candidate.sql,parser_final_smoke_candidate.sql,parser_final_smoke_v17_candidate.sql,parser_audio_final_candidate.sql,parser_audio_v19_candidate.sql,parser_five_slot_smoke_candidate.sql,parser_final_smoke.py,parser_held_replacement.py,parser_release_inventory.py,negative_http_transport.py,verify_qa_target.py} "$local_src/scripts/genie-qa/"
cp docs/runbooks/GENIE_QA_AUDIO_DIAGNOSTIC_CONTRACT.md "$local_src/docs/runbooks/"
sudo -u postgres /usr/bin/python3 "$local_src/scripts/genie-qa/test_parser_audio_diagnostic_local.py"
