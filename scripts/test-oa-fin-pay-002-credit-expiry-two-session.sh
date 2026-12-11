#!/usr/bin/env bash
# Disposable local replay only: actual gate release waits for company eligibility
# lock while invoice approval expires; company limit remains valid.
set -euo pipefail
fail() { echo "OA_FIN_PAY_002_EXPIRY_RACE_FAILURE: $*" >&2; exit 1; }
db_url="${DB_URL:-}"
[[ "$db_url" =~ ^postgres(ql)?://[^/]*@(127\.0\.0\.1|localhost|\[::1\])(:[0-9]+)?/[^?]+$ ]] || fail 'loopback DB_URL required'
work="$(mktemp -d)"
holder_pid=''
gate_pid=''
psql_cmd() { PGCONNECT_TIMEOUT=5 PGOPTIONS='-c lock_timeout=25s -c statement_timeout=40s' psql "$db_url" -X -v ON_ERROR_STOP=1 "$@"; }
cleanup() {
  [[ -z "$gate_pid" ]] || kill "$gate_pid" 2>/dev/null || true
  [[ -z "$holder_pid" ]] || kill "$holder_pid" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
# Fixed synthetic IDs, in the disposable database reset by the parent harness.
psql_cmd -q <<'SQL'
BEGIN;
SET LOCAL session_replication_role=replica;
INSERT INTO auth.users(id,email) VALUES
 ('e5150000-0000-4000-8000-000000000001','oa-expiry-gate@test.invalid'),
 ('e5150000-0000-4000-8000-000000000002','oa-expiry-finance@test.invalid');
INSERT INTO public.users(id,role,name,is_active) VALUES
 ('e5150000-0000-4000-8000-000000000001','GATE_SECURITY','Expiry Gate',true),
 ('e5150000-0000-4000-8000-000000000002','FINANCE_HEAD','Expiry Finance',true);
INSERT INTO public.companies(id,business_name,status)
 VALUES('e5150000-0000-4000-8000-000000000010','OA expiry race fixture','active');
INSERT INTO public.orders(id,company_id,order_number,order_origin,tracking_token,status,sales_order_value,advance_required)
 VALUES('e5150000-0000-4000-8000-000000000020','e5150000-0000-4000-8000-000000000010','OA-EXPIRY-RACE','MANUAL','oa-expiry-race','cleared_for_dispatch',118,0);
INSERT INTO public.sales_order_commercial_versions(id,order_id,version_number,source_channel,commercial_snapshot,snapshot_fingerprint,sales_order_value,advance_required,change_reason,correlation_id,idempotency_key,created_by)
 VALUES('e5150000-0000-4000-8000-000000000050','e5150000-0000-4000-8000-000000000020',1,'MANUAL','{}','oa-expiry-race-commercial',118,0,'fixture','oa-expiry-cv','oa-expiry-cv-key','e5150000-0000-4000-8000-000000000002');
INSERT INTO public.sales_order_proforma_invoices(id,order_id,commercial_version_id,commercial_version_number,frozen_commercial_snapshot,frozen_snapshot_fingerprint,status,customer_visible_pi_number,reason,source,correlation_id,idempotency_key,created_by,issued_by,issued_at)
 VALUES('e5150000-0000-4000-8000-000000000060','e5150000-0000-4000-8000-000000000020','e5150000-0000-4000-8000-000000000050',1,'{}','oa-expiry-race-pi','ISSUED','PI2026/12-515','fixture','MANUAL','oa-expiry-pi','oa-expiry-pi-key','e5150000-0000-4000-8000-000000000002','e5150000-0000-4000-8000-000000000002',statement_timestamp());
INSERT INTO public.b2b_dispatch_consignments(id,consignment_number,order_id,sequence_number,status,dispatch_mode,correlation_id)
 VALUES('e5150000-0000-4000-8000-000000000030','OA-EXPIRY-CONS','e5150000-0000-4000-8000-000000000020',1,'ready_to_load','road_transporter','oa-expiry-cons');
INSERT INTO public.b2b_dispatch_cartons(id,carton_code,consignment_id,carton_sequence,status,physical_location,net_weight,gross_weight,open_photo_ref,locked_by,locked_at)
 VALUES('e5150000-0000-4000-8000-000000000040','OA-EXPIRY-CARTON','e5150000-0000-4000-8000-000000000030',1,'ready_to_load','READY_TO_LOAD_BAY',5,6,'fixture/photo','e5150000-0000-4000-8000-000000000002',statement_timestamp());
INSERT INTO public.finance_dpl_receipts(id,order_id,company_id,commercial_version_id,external_dpl_id,dpl_version,dpl_fingerprint,dpl_snapshot,finalized_at,received_by,received_role,source_channel,evidence_reference,correlation_id,idempotency_key)
 VALUES('e5150000-0000-4000-8000-000000000070','e5150000-0000-4000-8000-000000000020','e5150000-0000-4000-8000-000000000010','e5150000-0000-4000-8000-000000000050','OA-EXPIRY-DPL',1,repeat('a',64),'{"carton_ids":["e5150000-0000-4000-8000-000000000040"]}',statement_timestamp(),'e5150000-0000-4000-8000-000000000002','FINANCE_HEAD','FINANCE','fixture/dpl','oa-expiry-dpl','oa-expiry-dpl-key');
INSERT INTO public.final_invoices(id,order_id,company_id,proforma_invoice_id,commercial_version_id,finance_dpl_receipt_id,invoice_number,invoice_date,taxable_total,tax_total,gross_total,status,document_reference,invoice_fingerprint,issued_by,issued_role,reason,correlation_id,idempotency_key)
 VALUES('e5150000-0000-4000-8000-000000000080','e5150000-0000-4000-8000-000000000020','e5150000-0000-4000-8000-000000000010','e5150000-0000-4000-8000-000000000060','e5150000-0000-4000-8000-000000000050','e5150000-0000-4000-8000-000000000070','OA-EXPIRY-INV',current_date,100,18,118,'ISSUED','fixture/invoice',repeat('b',64),'e5150000-0000-4000-8000-000000000002','FINANCE_HEAD','fixture','oa-expiry-inv','oa-expiry-inv-key');
INSERT INTO public.finance_clearance_events(id,order_id,company_id,proforma_invoice_id,commercial_version_id,clearance_type,decision,commercial_value,required_advance,verified_payment_amount,wallet_applied_amount,approved_credit_amount,covered_amount,reason,evidence_reference,actor_id,actor_role,source_channel,source_reference,correlation_id,idempotency_key,facts_snapshot,created_at)
 VALUES('e5150000-0000-4000-8000-000000000090','e5150000-0000-4000-8000-000000000020','e5150000-0000-4000-8000-000000000010','e5150000-0000-4000-8000-000000000060','e5150000-0000-4000-8000-000000000050','DISPATCH','GRANTED',118,0,0,0,118,118,'fixture','fixture','e5150000-0000-4000-8000-000000000002','FINANCE_HEAD','FINANCE','e5150000-0000-4000-8000-000000000080','oa-expiry-grant','oa-expiry-grant-key','{}',statement_timestamp());
INSERT INTO public.eway_bill_evidence(id,order_id,final_invoice_id,status,policy_reason,actor_id,actor_role,correlation_id,idempotency_key)
 VALUES('e5150000-0000-4000-8000-0000000000a0','e5150000-0000-4000-8000-000000000020','e5150000-0000-4000-8000-000000000080','NOT_REQUIRED','fixture below threshold','e5150000-0000-4000-8000-000000000002','FINANCE_HEAD','oa-expiry-eway','oa-expiry-eway-key');
INSERT INTO public.credit_requests(id,company_id,requested_by,credit_type,requested_amount,status,notes,expires_at)
 VALUES('e5150000-0000-4000-8000-0000000000b0','e5150000-0000-4000-8000-000000000010','e5150000-0000-4000-8000-000000000002','long_term_limit',1000,'approved','valid company limit',NULL);
INSERT INTO public.credit_requests(id,company_id,requested_by,credit_type,requested_amount,status,notes,order_id,proforma_invoice_id,commercial_version_id,expires_at)
 VALUES('e5150000-0000-4000-8000-0000000000b1','e5150000-0000-4000-8000-000000000010','e5150000-0000-4000-8000-000000000002','short_term_so',118,'approved','invoice approval','e5150000-0000-4000-8000-000000000020','e5150000-0000-4000-8000-000000000060','e5150000-0000-4000-8000-000000000050',NULL);
SET LOCAL session_replication_role=DEFAULT;
SELECT set_config('request.jwt.claims','{"sub":"e5150000-0000-4000-8000-000000000001","role":"authenticated","aal":"aal2"}',true);
SELECT public.record_b2b_dispatch_gate_scan_v1('e5150000-0000-4000-8000-000000000040','OA-EXPIRY-CARTON','oa-expiry-race-scan-key');
COMMIT;
SQL
# Positive control: run the same release while credit is valid, roll back ALL
# mutations including the fixture-only rollout switch.
psql_cmd -q <<'SQL'
BEGIN;
UPDATE public.finance_credit_exposure_rollout SET enabled=true WHERE singleton;
SELECT set_config('request.jwt.claims','{"sub":"e5150000-0000-4000-8000-000000000001","role":"authenticated","aal":"aal2"}',true);
DO $test$
DECLARE result jsonb;
BEGIN
 result:=public.release_b2b_dispatch_carton_at_gate_v1('e5150000-0000-4000-8000-000000000040',
   (SELECT id FROM public.operational_scan_records WHERE correlation_id='b2b-gate-scan:oa-expiry-race-scan-key'));
 IF result->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'positive gate control failed: %',result; END IF;
END;
$test$;
ROLLBACK;
SQL
# Start the invoice expiry clock only after the positive control.
psql_cmd -q <<'SQL'
BEGIN;
SET LOCAL session_replication_role=replica;
UPDATE public.credit_requests SET expires_at=clock_timestamp()+interval '12 seconds'
 WHERE id='e5150000-0000-4000-8000-0000000000b1';
COMMIT;
SQL
PGAPPNAME=oa_expiry_holder psql_cmd -q >"$work/holder.log" 2>&1 <<'SQL' &
BEGIN;
SELECT public.lock_finance_dispatch_eligibility_company_v1('e5150000-0000-4000-8000-000000000010');
SELECT pg_sleep_until(expires_at+interval '200 milliseconds') FROM public.credit_requests WHERE id='e5150000-0000-4000-8000-0000000000b1';
ROLLBACK;
SQL
holder_pid=$!
ready=f
for _ in $(seq 1 100); do
  ready="$(psql_cmd -Atq -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name='oa_expiry_holder' AND wait_event='PgSleep')")"
  [[ "$ready" == t ]] && break
  sleep 0.05
done
[[ "$ready" == t ]] || fail "holder never acquired company lock: $(cat "$work/holder.log")"
PGAPPNAME=oa_expiry_gate psql_cmd -q >"$work/gate.log" 2>&1 <<'SQL' &
BEGIN;
UPDATE public.finance_credit_exposure_rollout SET enabled=true WHERE singleton;
SELECT set_config('request.jwt.claims','{"sub":"e5150000-0000-4000-8000-000000000001","role":"authenticated","aal":"aal2"}',true);
DO $test$
DECLARE result jsonb; deadline timestamptz;
BEGIN
 SELECT expires_at INTO STRICT deadline FROM public.credit_requests WHERE id='e5150000-0000-4000-8000-0000000000b1';
 IF statement_timestamp()>=deadline THEN RAISE EXCEPTION 'release did not start before expiry'; END IF;
 result:=public.release_b2b_dispatch_carton_at_gate_v1('e5150000-0000-4000-8000-000000000040',
   (SELECT id FROM public.operational_scan_records WHERE correlation_id='b2b-gate-scan:oa-expiry-race-scan-key'));
 IF clock_timestamp()<=deadline OR result->>'ok' IS DISTINCT FROM 'false'
   OR NOT coalesce((result->'blockers') @> '[{"code":"finance_dispatch_clearance_required","message":"FINANCE_DISPATCH_CURRENT_CREDIT_INSUFFICIENT"}]'::jsonb,false)
   OR jsonb_array_length(result->'blockers')<>1 THEN RAISE EXCEPTION 'wrong post-expiry release outcome: %',result; END IF;
 IF (SELECT status FROM public.b2b_dispatch_cartons WHERE id='e5150000-0000-4000-8000-000000000040') IS DISTINCT FROM 'ready_to_load'
   OR EXISTS(SELECT 1 FROM public.b2b_dispatch_gate_decisions WHERE carton_id='e5150000-0000-4000-8000-000000000040' AND decision='released')
   OR (public.credit_exposure_company_v1('e5150000-0000-4000-8000-000000000010',clock_timestamp())->>'sanctioned_limit_minor')::bigint<>100000
   THEN RAISE EXCEPTION 'carton mutated or company limit expired'; END IF;
END;
$test$;
ROLLBACK;
SQL
gate_pid=$!
blocked=f
for _ in $(seq 1 100); do
  blocked="$(psql_cmd -Atq -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity g JOIN pg_stat_activity h ON h.application_name='oa_expiry_holder' WHERE g.application_name='oa_expiry_gate' AND h.pid=ANY(pg_blocking_pids(g.pid)) AND g.wait_event_type='Lock' AND g.wait_event='advisory' AND clock_timestamp()<(SELECT expires_at FROM public.credit_requests WHERE id='e5150000-0000-4000-8000-0000000000b1'))")"
  [[ "$blocked" == t ]] && break
  sleep 0.05
done
[[ "$blocked" == t ]] || fail "gate was not observed blocked before expiry: $(cat "$work/gate.log")"
wait "$holder_pid" || fail "holder failed: $(cat "$work/holder.log")"
holder_pid=''
wait "$gate_pid" || fail "gate failed: $(cat "$work/gate.log")"
gate_pid=''
# Verify rollback preserved default-off rollout and no physical release.
[[ "$(psql_cmd -Atq -c "SELECT NOT enabled FROM public.finance_credit_exposure_rollout WHERE singleton")" == t ]] || fail 'rollout leaked'
echo 'OA_FIN_PAY_002_EXPIRY_RACE: PASS (valid-credit release control; observed company lock wait; expired invoice denial; unchanged carton)'
