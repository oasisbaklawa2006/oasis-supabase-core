#!/usr/bin/env bash
# PR-only canonical local Supabase race certification. No managed credentials,
# project linking, deployment or remote database input.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
work="$(mktemp -d)"
cleanup() { supabase stop --no-backup >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
source scripts/lib/local-supabase-start.sh
sanitize_log() { sed -E 's|(postgres(ql)?://[^:[:space:]]+:)[^@[:space:]]+@|\1[REDACTED]@|g; s/(key|token|password|secret|jwt)[^[:space:]]*[[:space:]]*[:=][[:space:]]*[^[:space:]]+/[REDACTED]/gi' "$1" > "$2"; }
local_supabase_start_bounded "$work/start" "$work/start-sanitized"
supabase db reset --local
db_url="$(supabase status -o env 2>/dev/null | awk -F= '$1=="DB_URL"{sub(/^DB_URL=/,"");print;exit}' | tr -d '"')"
[[ "$db_url" =~ ^postgres(ql)?://postgres:postgres@(127\.0\.0\.1|localhost):[0-9]+/postgres$ ]] || { echo 'WA18 local-only database identity required'; exit 1; }
query() { PGCONNECT_TIMEOUT=5 PGOPTIONS='-c lock_timeout=20000 -c statement_timeout=45000' psql "$db_url" -X -qAt -v ON_ERROR_STOP=1 "$@"; }
test "$(query -c 'SELECT current_database()')" = postgres
# Fixed synthetic fixtures, only in this disposable local stack.
query <<'SQL'
CREATE SCHEMA wa18_cert_fixture;
GRANT USAGE ON SCHEMA wa18_cert_fixture TO service_role;
CREATE FUNCTION wa18_cert_fixture.actor(n integer) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$
 SELECT ('a9100000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid
$$;
CREATE FUNCTION wa18_cert_fixture.session_id(n integer) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$
 SELECT ('a9200000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid
$$;
CREATE FUNCTION wa18_cert_fixture.order_id(n integer) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$
 SELECT ('a9300000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid
$$;
CREATE FUNCTION wa18_cert_fixture.key(n integer) RETURNS text LANGUAGE sql IMMUTABLE AS $$
 SELECT 'barcode_app|dispatch_gate|CTN-SO-2099-99880'||n||'|'||wa18_cert_fixture.order_id(n)::text
$$;
CREATE FUNCTION wa18_cert_fixture.payload(n integer) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
 SELECT jsonb_build_object('contract_version','1.0','source_app','barcode_app','order_id',wa18_cert_fixture.order_id(n),
 'order_number','SO-2099-99880'||n,'scan_type','dispatch_gate','verification_type','gate_check','entity_type','order',
 'barcode_value','CTN-SO-2099-99880'||n,'expected_barcode','CTN-SO-2099-99880'||n,'verification_status','verified','scan_source','barcode_app_gate_scan')
$$;
CREATE FUNCTION wa18_cert_fixture.raw(n integer) RETURNS text LANGUAGE sql IMMUTABLE AS $$
 SELECT jsonb_build_object('idempotency_key',wa18_cert_fixture.key(n),'payload',wa18_cert_fixture.payload(n))::text
$$;
CREATE FUNCTION wa18_cert_fixture.commit_scan(n integer) RETURNS jsonb LANGUAGE sql SECURITY INVOKER AS $$
 SELECT public.wa18_provider_commit_v1(wa18_cert_fixture.key(n),wa18_cert_fixture.payload(n),
 encode(extensions.digest(convert_to(wa18_cert_fixture.raw(n),'UTF8'),'sha256'),'hex'),wa18_cert_fixture.raw(n))
$$;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA wa18_cert_fixture TO service_role;
INSERT INTO auth.users(id,aud,role,email)
 SELECT wa18_cert_fixture.actor(n),'authenticated','authenticated','wa18-race-'||n||'@test.invalid' FROM generate_series(1,4) n;
INSERT INTO public.users(id,role,is_active)
 SELECT wa18_cert_fixture.actor(n),'GATE_SECURITY',true FROM generate_series(1,4) n
 ON CONFLICT(id) DO UPDATE SET role=EXCLUDED.role,is_active=EXCLUDED.is_active;
INSERT INTO auth.sessions(id,user_id,created_at,updated_at,not_after)
 SELECT wa18_cert_fixture.session_id(n),wa18_cert_fixture.actor(n),now(),now(),now()+interval '1 hour' FROM generate_series(1,4) n;
INSERT INTO public.orders(id,order_number,tracking_token,order_origin,status)
 SELECT wa18_cert_fixture.order_id(n),'SO-2099-99880'||n,'wa18-race-'||n,'SALES','cleared_for_dispatch' FROM generate_series(1,4) n;
INSERT INTO public.ols_scan_history(id,scan_value,scan_context,user_id,result,metadata)
 SELECT public.trace_scan_history_id_v1(wa18_cert_fixture.key(n)),wa18_cert_fixture.payload(n)->>'barcode_value','gate_ctn_so',
 wa18_cert_fixture.actor(n),'green',jsonb_build_object('central_idempotency_key',wa18_cert_fixture.key(n),'central_payload',wa18_cert_fixture.payload(n))
 FROM generate_series(1,4) n;
INSERT INTO auth.users(id,aud,role,email)
 VALUES(wa18_cert_fixture.actor(9),'authenticated','authenticated','wa18-race-admin@test.invalid');
INSERT INTO public.users(id,role,is_active,email)
 VALUES(wa18_cert_fixture.actor(9),'admin',true,'wa18-race-admin@test.invalid')
 ON CONFLICT(id) DO UPDATE SET role=EXCLUDED.role,is_active=EXCLUDED.is_active;
SET ROLE service_role;
SELECT public.trace_scan_claim_v2(wa18_cert_fixture.actor(n),wa18_cert_fixture.session_id(n),
 wa18_cert_fixture.key(n),wa18_cert_fixture.payload(n),public.trace_scan_history_id_v1(wa18_cert_fixture.key(n))) FROM generate_series(1,4) n;
RESET ROLE;
SQL
wait_for_query() {
  local statement="$1"
  for attempt in $(seq 1 60); do
    if [[ "$(query -c "$statement")" == t ]]; then return 0; fi
    sleep 0.1
  done
  echo 'Expected overlapping database lock was not observed' >&2
  return 1
}
# Prove true overlap using pg_blocking_pids, then compare persisted receipts.
query -c 'BEGIN; SET LOCAL ROLE service_role; SELECT wa18_cert_fixture.commit_scan(1); SELECT pg_sleep(10); COMMIT;' > "$work/a" &
a=$!
wait_for_query "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE pid<>pg_backend_pid() AND wait_event='PgSleep' AND query LIKE '%commit_scan(1)%')"
query -c 'SET ROLE service_role; SELECT wa18_cert_fixture.commit_scan(1);' > "$work/b" &
b=$!
wait_for_query "SELECT EXISTS(SELECT 1 FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid)) WHERE b.wait_event_type='Lock' AND b.query LIKE '%commit_scan(1)%' AND a.wait_event='PgSleep' AND a.query LIKE '%commit_scan(1)%')"
wait "$a"; wait "$b"
grep -m1 '^{' "$work/a" > "$work/receipt-a"
grep -m1 '^{' "$work/b" > "$work/receipt-b"
cmp "$work/receipt-a" "$work/receipt-b"
test "$(query -c 'SELECT count(*) FROM public.wa18_provider_receipt_links WHERE idempotency_key=wa18_cert_fixture.key(1)')" = 1
test "$(query -c 'SELECT count(*) FROM public.operational_scan_records WHERE idempotency_key=wa18_cert_fixture.key(1)')" = 1
echo WA18_CANONICAL_CONCURRENT_REPLAY_PASS

# A real legacy alias attempts to insert while the provider's key is locked.
query -c 'BEGIN; SET LOCAL ROLE service_role; SELECT wa18_cert_fixture.commit_scan(2); SELECT pg_sleep(10); COMMIT;' > "$work/holder" &
holder=$!
wait_for_query "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE pid<>pg_backend_pid() AND wait_event='PgSleep' AND query LIKE '%commit_scan(2)%')"
query -c "INSERT INTO public.operational_scan_records(id,scan_type,verification_type,entity_type,entity_id,order_id,barcode_value,expected_barcode,verification_status,scan_source,actor_id,actor_role,correlation_id,idempotency_key,metadata) VALUES(gen_random_uuid(),'dispatch_gate','gate_check','order',wa18_cert_fixture.order_id(2),wa18_cert_fixture.order_id(2),'CTN-SO-2099-998802','CTN-SO-2099-998802','verified','barcode_app_gate_scan',wa18_cert_fixture.actor(2),'GATE_SECURITY','wa18-canonical-race-legacy',upper(wa18_cert_fixture.key(2)),'{}');" > "$work/legacy" 2>&1 &
legacy=$!
wait_for_query "SELECT EXISTS(SELECT 1 FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid)) WHERE b.wait_event_type='Lock' AND b.query LIKE '%wa18-canonical-race-legacy%' AND a.wait_event='PgSleep' AND a.query LIKE '%commit_scan(2)%')"
wait "$holder"
if wait "$legacy"; then echo 'Concurrent legacy alias accepted' >&2; exit 1; fi
grep -Fq 'WA18_PROVIDER_KEY_ALREADY_COMMITTED' "$work/legacy"
test "$(query -c 'SELECT count(*) FROM public.operational_scan_records WHERE lower(idempotency_key)=lower(wa18_cert_fixture.key(2))')" = 1
echo WA18_CANONICAL_LEGACY_COLLISION_PASS

# Expire the session while an admitted provider request waits on the order row.
query -c "UPDATE auth.sessions SET not_after=clock_timestamp()+interval '10 seconds' WHERE id=wa18_cert_fixture.session_id(3)"
query -c 'BEGIN; SELECT id FROM public.orders WHERE id=wa18_cert_fixture.order_id(3) FOR UPDATE; SELECT pg_sleep(13); COMMIT;' > "$work/order-holder" &
order_holder=$!
wait_for_query "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE pid<>pg_backend_pid() AND wait_event='PgSleep' AND query LIKE '%order_id(3)%FOR UPDATE%')"
query -c 'SET ROLE service_role; SELECT wa18_cert_fixture.commit_scan(3);' > "$work/expired" 2>&1 &
expired=$!
wait_for_query "SELECT EXISTS(SELECT 1 FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid)) WHERE b.wait_event_type='Lock' AND b.query LIKE '%commit_scan(3)%' AND a.wait_event='PgSleep' AND a.query LIKE '%order_id(3)%FOR UPDATE%') AND EXISTS(SELECT 1 FROM auth.sessions WHERE id=wa18_cert_fixture.session_id(3) AND not_after>clock_timestamp())"
wait "$order_holder"
if wait "$expired"; then echo 'Expired session committed evidence' >&2; exit 1; fi
grep -Fq 'WA18_PROVIDER_ACTOR_SESSION_DENIED' "$work/expired"
test "$(query -c 'SELECT count(*) FROM public.wa18_provider_receipt_links WHERE idempotency_key=wa18_cert_fixture.key(3)')" = 0
test "$(query -c 'SELECT count(*) FROM public.operational_scan_records WHERE idempotency_key=wa18_cert_fixture.key(3)')" = 0
echo WA18_CANONICAL_SESSION_EXPIRY_RACE_PASS

# Reproduce staff provisioning's users-row -> membership-table write order.
# Hold the user row, start the provider, prove it waits on the provisioning
# transaction, then call the actual canonical grant RPC in that same transaction.
query -c "BEGIN; SELECT id FROM public.users WHERE id=wa18_cert_fixture.actor(4) FOR UPDATE; SELECT pg_sleep(10); SET LOCAL request.jwt.claim.role='service_role'; SET LOCAL ROLE service_role; SELECT (public.grant_staff_role(wa18_cert_fixture.actor(4),'wa18-race-4@test.invalid','WA18 Race Staff','rgs_admin',wa18_cert_fixture.actor(9))).role; COMMIT;" > "$work/provision" 2>&1 &
provision=$!
wait_for_query "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE pid<>pg_backend_pid() AND wait_event='PgSleep' AND query LIKE '%grant_staff_role%wa18-race-4%')"
query -c 'SET ROLE service_role; SELECT wa18_cert_fixture.commit_scan(4);' > "$work/provision-provider" 2>&1 &
provider=$!
wait_for_query "SELECT EXISTS(SELECT 1 FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid)) WHERE b.wait_event_type='Lock' AND b.query LIKE '%commit_scan(4)%' AND a.wait_event='PgSleep' AND a.query LIKE '%grant_staff_role%wa18-race-4%')"
if ! wait "$provision"; then cat "$work/provision" >&2; exit 1; fi
grep -Fxq 'rgs_admin' "$work/provision"
if wait "$provider"; then echo 'Provider accepted reassigned actor' >&2; exit 1; fi
grep -Fq 'WA18_PROVIDER_ROLE_DENIED' "$work/provision-provider"
test "$(query -c 'SELECT count(*) FROM public.wa18_provider_receipt_links WHERE idempotency_key=wa18_cert_fixture.key(4)')" = 0
test "$(query -c 'SELECT count(*) FROM public.operational_scan_records WHERE idempotency_key=wa18_cert_fixture.key(4)')" = 0
echo WA18_CANONICAL_STAFF_PROVISIONING_RACE_PASS
