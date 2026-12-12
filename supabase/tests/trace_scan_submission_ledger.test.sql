-- Contract test for 20261209110000_trace_scan_submission_ledger.
begin;
select plan(19);
select has_table('public', 'ols_central_scan_submissions', 'Core owns the Trace ledger');
select has_index('public', 'ols_central_scan_submissions', 'ols_central_scan_submissions_status_idx', 'status lookup is indexed');
select ok((select relrowsecurity from pg_class
           where oid = 'public.ols_central_scan_submissions'::regclass), 'RLS enabled');
select is((select count(*) from pg_policy
           where polrelid = 'public.ols_central_scan_submissions'::regclass), 0::bigint, 'no direct client policy');
select ok(not has_table_privilege('anon', 'public.ols_central_scan_submissions', 'SELECT,INSERT,UPDATE'),
          'anonymous role cannot access the ledger');
select ok(not has_table_privilege('authenticated', 'public.ols_central_scan_submissions', 'SELECT,INSERT,UPDATE'),
          'authenticated role cannot bypass the submit service');
set local role service_role;
select lives_ok($$insert into public.ols_central_scan_submissions (idempotency_key, status)
                 values ('trace-ledger-pgtap', 'retry_pending')$$, 'service can enqueue a submission');
select throws_ok($$insert into public.ols_central_scan_submissions (idempotency_key)
                   values ('trace-ledger-pgtap')$$, '23505', null, 'duplicate key rejected');
select throws_ok($$update public.ols_central_scan_submissions set status = 'unknown'
                   where idempotency_key = 'trace-ledger-pgtap'$$, '23514', null, 'invalid state rejected');
select throws_ok($$update public.ols_central_scan_submissions
                   set status = 'submitted', submitted_at = now(), readback_state = 'confirmed', readback_confirmed_at = now(), central_reference = 'DRY-RUN-1'
                   where idempotency_key = 'trace-ledger-pgtap'$$, '23514', null, 'dry-run cannot acknowledge');
select throws_ok($$update public.ols_central_scan_submissions
                   set status = 'submitted', submitted_at = now(), readback_state = 'confirmed', readback_confirmed_at = now()
                   where idempotency_key = 'trace-ledger-pgtap'$$, '23514', null, 'missing receipt cannot acknowledge');
select throws_ok($$update public.ols_central_scan_submissions
                   set status = 'submitted', submitted_at = now(), readback_state = 'confirmed', readback_confirmed_at = now(), central_reference = null
                   where idempotency_key = 'trace-ledger-pgtap'$$, '23514', null, 'null receipt with timestamp rejected');
select throws_ok($$update public.ols_central_scan_submissions
                   set status = 'submitted', submitted_at = now(), readback_state = 'confirmed', readback_confirmed_at = now(), central_reference = E'\t\n\r\f' || chr(11)
                   where idempotency_key = 'trace-ledger-pgtap'$$, '23514', null, 'control-whitespace-only receipt rejected');
select throws_ok($$update public.ols_central_scan_submissions
                   set status = 'submitted', submitted_at = now(), readback_state = 'confirmed', readback_confirmed_at = now(), central_reference = chr(160)
                   where idempotency_key = 'trace-ledger-pgtap'$$, '23514', null, 'nonbreaking-space receipt rejected');
select throws_ok($$update public.ols_central_scan_submissions
                   set status = 'submitted', submitted_at = now(), readback_state = 'confirmed', readback_confirmed_at = now(), central_reference = 'dry run 1'
                   where idempotency_key = 'trace-ledger-pgtap'$$, '23514', null, 'space-separated dry-run rejected');
select throws_ok($$update public.ols_central_scan_submissions
                   set status = 'submitted', submitted_at = now(), readback_state = 'confirmed', readback_confirmed_at = now(), central_reference = E'\tDRY_run-1'
                   where idempotency_key = 'trace-ledger-pgtap'$$, '23514', null, 'underscore dry-run rejected');
select throws_ok($$update public.ols_central_scan_submissions
                   set status = 'submitted', submitted_at = now(), readback_state = 'confirmed', readback_confirmed_at = now(), central_reference = chr(160) || 'dry-run-2'
                   where idempotency_key = 'trace-ledger-pgtap'$$, '23514', null, 'nonbreaking-space-prefixed dry-run rejected');
select throws_ok($$update public.ols_central_scan_submissions
                   set status = 'submitted', submitted_at = now(), readback_state = 'confirmed', readback_confirmed_at = now(), central_reference = '   '
                   where idempotency_key = 'trace-ledger-pgtap'$$, '23514', null, 'space-only receipt rejected');
select lives_ok($$update public.ols_central_scan_submissions
                 set status = 'submitted', central_reference = 'CS-existing-pgtap-verified', submitted_at = now(), readback_state = 'confirmed', readback_confirmed_at = now()
                 where idempotency_key = 'trace-ledger-pgtap'$$, 'service can acknowledge a submission');
reset role;
select * from finish();
rollback;
