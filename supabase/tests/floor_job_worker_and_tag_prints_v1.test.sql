begin;
-- Contract coverage for 20270102150000_floor_job_worker_and_tag_prints_v1.sql
-- Synthetic rows only; everything rolls back.
select plan(10);

set local session_replication_role = replica;
insert into auth.users (id, email) values
 ('52000000-0000-0000-0000-000000000001','floor-ops@example.invalid'),
 ('52000000-0000-0000-0000-000000000002','floor-sales@example.invalid');
insert into public.users (id, role, is_active) values
 ('52000000-0000-0000-0000-000000000001','operations_manager',true),
 ('52000000-0000-0000-0000-000000000002','sales_executive',true);
insert into public.production_jobs (id, department, canonical_department, assigned_qty, status) values
 ('52000000-0000-0000-0000-00000000a001','BAKERY','BAKERY',5,'in_production'),
 ('52000000-0000-0000-0000-00000000a002','BAKERY','BAKERY',5,'completed');
insert into public.production_batches_v1
 (id, batch_code, house_code, mfg_date, shift_code, seq, job_id, base_batch_id, suffix_no, client_request_id, minted_by)
values ('52000000-0000-0000-0000-00000000b001','TEST-BATCH-1','BK',current_date,'A',1,
 '52000000-0000-0000-0000-00000000a001',null,null,'floor-test-mint',
 '52000000-0000-0000-0000-000000000001');
set local session_replication_role = origin;

select ok(
  not has_function_privilege('anon', 'public.set_production_job_worker_v1(uuid,text)', 'execute')
  and not has_function_privilege('anon', 'public.record_production_tag_print_v1(uuid,integer,text,text)', 'execute')
  and not has_table_privilege('authenticated', 'public.production_tag_prints_v1', 'insert'),
  'anon runs neither function and staff cannot write the log directly');

set local role authenticated;
select set_config('request.jwt.claims','{"sub":"52000000-0000-0000-0000-000000000002","role":"authenticated"}',true);
select set_config('request.jwt.claim.sub','52000000-0000-0000-0000-000000000002',true);
select throws_ok($$select public.set_production_job_worker_v1('52000000-0000-0000-0000-00000000a001','Ravi')$$,
  '42501', null, 'sales cannot name a worker');
select throws_ok($$select public.record_production_tag_print_v1('52000000-0000-0000-0000-00000000b001',2,null,'p0')$$,
  '42501', null, 'sales cannot log a print');

select set_config('request.jwt.claims','{"sub":"52000000-0000-0000-0000-000000000001","role":"authenticated"}',true);
select set_config('request.jwt.claim.sub','52000000-0000-0000-0000-000000000001',true);
select is((public.set_production_job_worker_v1('52000000-0000-0000-0000-00000000a001','  Ravi ')).worker_name, 'Ravi', 'name is saved trimmed');
select is((public.set_production_job_worker_v1('52000000-0000-0000-0000-00000000a001','')).worker_name, null, 'an empty name clears it');
select throws_ok($$select public.set_production_job_worker_v1('52000000-0000-0000-0000-00000000a002','Ravi')$$,
  'P0001', 'This job is finished', 'a finished job keeps its record');
select is((public.record_production_tag_print_v1('52000000-0000-0000-0000-00000000b001',2,null,'p1')).trays, 2, 'first print needs no reason');
select throws_ok($$select public.record_production_tag_print_v1('52000000-0000-0000-0000-00000000b001',1,null,'p2')$$,
  '22023', 'REPRINT_REASON_REQUIRED', 'a reprint needs a reason');
select is((public.record_production_tag_print_v1('52000000-0000-0000-0000-00000000b001',1,'Tag torn','p2')).reason, 'Tag torn', 'reprint with a reason is logged');
select is((public.record_production_tag_print_v1('52000000-0000-0000-0000-00000000b001',1,'Tag torn','p2')).trays, 1, 'a retried request is not logged twice');

select * from finish();
rollback;
