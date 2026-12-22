begin;
-- Contract coverage for 20261222150000_production_batch_code_v1.sql.
select plan(64);

insert into public.users (id, role) values
  ('15000000-0000-0000-0000-000000000001', 'PROD_FUSION'),
  ('15000000-0000-0000-0000-000000000002', 'PROD_ARABIC'),
  ('15000000-0000-0000-0000-000000000003', 'SUPER_ADMIN');
insert into public.products (id, name, category, sku, hsn_code, production_department) values
  ('25000000-0000-0000-0000-000000000001', 'Batch Fixture Bar', 'sweets', 'BATCH-FIXTURE', '1905', 'fusion_sweets');
insert into public.production_jobs (id, product_id, department, assigned_qty, status) values
  ('35000000-0000-0000-0000-000000000001', '25000000-0000-0000-0000-000000000001', 'fusion_sweets', 40, 'in_production'),
  ('35000000-0000-0000-0000-000000000002', '25000000-0000-0000-0000-000000000001', 'fusion_sweets', 40, 'in_production'),
  ('35000000-0000-0000-0000-000000000003', '25000000-0000-0000-0000-000000000001', 'dates', 10, 'in_production');

-- Access surface.
select is(has_function_privilege('anon', 'public.mint_production_batch_v1(uuid,text,text)', 'execute'), false, 'anon cannot mint');
select is(has_function_privilege('anon', 'public.mint_production_batch_child_v1(uuid,text,text)', 'execute'), false, 'anon cannot mint a child');
select is(has_table_privilege('authenticated', 'public.production_batches_v1', 'insert'), false, 'authenticated cannot insert batch rows directly');
select is(has_table_privilege('service_role', 'public.production_batches_v1', 'insert'), false, 'service_role cannot insert batch rows directly');
select hasnt_function('public', 'mint_production_batch_v1', array['uuid','text','text','text'], 'no overload accepts a client batch code');

select matches(
  (select prosrc from pg_proc where oid = 'public.mint_production_batch_v1(uuid,text,text)'::regprocedure),
  'assert_production_batch_authority_v1.*FOR UPDATE.*assert_production_batch_authority_v1',
  'authority is checked before the job row lock and again under it');

select matches(
  (select prosrc from pg_proc where oid = 'public.mint_production_batch_child_v1(uuid,text,text)'::regprocedure),
  'assert_production_batch_authority_v1.*FOR UPDATE.*assert_production_batch_authority_v1',
  'child minting uses the same check, lock, re-check order');

-- IST shift-start date.
select is(public.production_shift_date_v1('2026-12-22 04:00+00', '06:00', '14:00', 0), '2026-12-22'::date, 'day shift uses the IST date');
select is(public.production_shift_date_v1('2026-12-21 17:00+00', '22:00', '06:00', 0), '2026-12-21'::date, 'night shift before midnight IST keeps the start date');
select is(public.production_shift_date_v1('2026-12-21 20:00+00', '22:00', '06:00', 0), '2026-12-21'::date, 'night shift after midnight IST keeps the previous start date');
select is(public.production_shift_date_v1('2026-12-22 06:00+00', '22:00', '06:00', 0), null::date, 'outside the window there is no shift date');

select is(
  (select string_agg(code || '=' || coalesce(public.production_house_code_v1(code), '-'), ',' order by code)
     from public.production_departments),
  'ARABIC_SWEETS=AR,BAKERY=BK,CHOCOLATES_CONFECTIONERY=CH,FUSION_SWEETS=FU,SEASONED_NUTS_MIXES=NM',
  'every Core production department has a house code');
select is(public.production_house_code_v1('SOMETHING_NEW'), null::text, 'an unknown department gets no house code');

set local request.jwt.claim.sub = '15000000-0000-0000-0000-000000000001';
set local request.jwt.claim.role = 'authenticated';

-- Configured shifts and their IST boundaries (03:30 UTC is 09:00 IST).
select is(
  (select string_agg(shift_code || ' ' || to_char(starts_at, 'HH24:MI') || '-' || to_char(ends_at, 'HH24:MI')
     || case when festival_only then ' festival' else '' end, ', ' order by shift_code)
     from public.production_shift_windows_v1),
  'A 09:00-13:00, B 14:00-19:00, C 20:00-01:00 festival', 'the three owner-defined shifts are seeded');
select is(public.production_shift_date_v1('2026-12-22 03:30+00', '09:00', '13:00', 0), '2026-12-22'::date, 'A opens at 09:00 IST');
select is(public.production_shift_date_v1('2026-12-22 07:30+00', '09:00', '13:00', 0), null::date, 'A is closed at 13:00 IST');
select is(public.production_shift_date_v1('2026-12-22 19:00+00', '20:00', '01:00', 0), '2026-12-22'::date, 'C at 00:30 IST belongs to the previous day');
select is(public.production_shift_date_v1('2026-12-22 19:30+00', '20:00', '01:00', 0), null::date, 'C is closed at 01:00 IST');
-- 30-minute grace, using the seeded windows (IST = UTC + 05:30).
select is(
  (select string_agg(distinct grace_minutes::text, ',') from public.production_shift_windows_v1),
  '30', 'every seeded shift has a 30-minute grace');
select is(
  (select public.production_shift_date_v1(c.at, w.starts_at, w.ends_at, w.grace_minutes)
     from public.production_shift_windows_v1 w where w.shift_code = c.shift),
  c.expected, c.label)
from (values
  ('A', '2026-12-22 13:00+05:30'::timestamptz, '2026-12-22'::date, 'A grace opens at 13:00'),
  ('A', '2026-12-22 13:29:59+05:30', '2026-12-22', 'A grace runs to just before 13:30'),
  ('A', '2026-12-22 13:30+05:30', null, 'A rejects 13:30'),
  ('A', '2026-12-22 08:59+05:30', null, 'grace does not open A early'),
  ('B', '2026-12-22 19:00+05:30', '2026-12-22', 'B grace opens at 19:00'),
  ('B', '2026-12-22 19:29:59+05:30', '2026-12-22', 'B grace runs to just before 19:30'),
  ('B', '2026-12-22 19:30+05:30', null, 'B rejects 19:30'),
  ('B', '2026-12-22 13:45+05:30', null, 'B rejects the gap before it starts'),
  ('C', '2026-12-23 01:00+05:30', '2026-12-22', 'C grace keeps the start date'),
  ('C', '2026-12-23 01:29:59+05:30', '2026-12-22', 'C grace runs to just before 01:30'),
  ('C', '2026-12-23 01:30+05:30', null, 'C rejects 01:30'),
  ('C', '2026-12-23 08:59+05:30', null, 'C rejects the early morning')
) as c (shift, at, expected, label);
select is((select count(*)::int from public.production_festival_days_v1), 0, 'no festival dates are assumed');
select is(has_function_privilege('anon', 'public.set_production_festival_day_v1(date,boolean)', 'execute'), false, 'anon cannot mark festival days');
select throws_ok(
  $$ select public.mint_production_batch_v1('35000000-0000-0000-0000-000000000001', 'Z', 'req-none') $$,
  'P0001', 'Shift Z is not configured', 'an unknown shift cannot mint');

-- All-day windows keep the minting tests independent of the wall clock (rolled back with the test).
update public.production_shift_windows_v1 set starts_at = '00:00', ends_at = '24:00';

select throws_like(
  $$ select public.mint_production_batch_v1('35000000-0000-0000-0000-000000000001', 'C', 'req-c') $$,
  'Shift C runs on festival days only%', 'C is closed on an unmarked day');
select throws_ok(
  $$ select public.set_production_festival_day_v1((clock_timestamp() at time zone 'Asia/Kolkata')::date, true) $$,
  '42501', 'Not authorised', 'a department user cannot open the festival shift');
set local request.jwt.claim.sub = '15000000-0000-0000-0000-000000000003';
select public.set_production_festival_day_v1((clock_timestamp() at time zone 'Asia/Kolkata')::date, true);
set local request.jwt.claim.sub = '15000000-0000-0000-0000-000000000001';
select matches(
  (public.mint_production_batch_v1('35000000-0000-0000-0000-000000000002', 'C', 'req-c')).batch_code,
  '^OAS-FU-[0-9]{6}-C-0001$', 'C mints once the day is marked');
create temp table expected as
  select 'OAS-FU-' || to_char((clock_timestamp() at time zone 'Asia/Kolkata')::date, 'YYMMDD') || '-' as prefix;

select is(
  (public.mint_production_batch_v1('35000000-0000-0000-0000-000000000001', 'A', 'req-1')).batch_code,
  (select prefix || 'A-0001' from expected), 'first batch has the locked format and sequence 0001');
select is(
  (public.mint_production_batch_v1('35000000-0000-0000-0000-000000000001', 'A', 'req-1')).batch_code,
  (select prefix || 'A-0001' from expected), 'replaying client_request_id returns the same batch');
select is(
  (public.mint_production_batch_v1('35000000-0000-0000-0000-000000000002', 'A', 'req-2')).batch_code,
  (select prefix || 'A-0002' from expected), 'the replay burned no sequence number');
select is(
  (public.mint_production_batch_v1('35000000-0000-0000-0000-000000000001', 'B', 'req-3')).batch_code,
  (select prefix || 'B-0001' from expected), 'each shift has its own sequence');
select throws_ok(
  $$ select public.mint_production_batch_v1('35000000-0000-0000-0000-000000000002', 'A', 'req-1') $$,
  '22023', 'client_request_id was already used with different input', 'client_request_id cannot be reused for another job');

update public.production_batch_sequences_v1 set last_seq = 9999 where shift_code = 'B';
select throws_like(
  $$ select public.mint_production_batch_v1('35000000-0000-0000-0000-000000000001', 'B', 'req-full') $$,
  'Batch sequence exhausted%', 'sequence stops at 9999');

set local request.jwt.claim.sub = '15000000-0000-0000-0000-000000000002';
select throws_ok(
  $$ select public.mint_production_batch_v1('35000000-0000-0000-0000-000000000001', 'A', 'req-x') $$,
  '42501', 'Actor is not authorised for department FUSION_SWEETS', 'another department cannot mint');
set local request.jwt.claim.sub = '15000000-0000-0000-0000-000000000003';
select matches(
  (public.mint_production_batch_v1('35000000-0000-0000-0000-000000000003', 'A', 'req-d')).batch_code,
  '^OAS-FU-[0-9]{6}-A-[0-9]{4}$', 'a dates job mints under Fusion, as Core classifies it');
set local request.jwt.claim.sub = '15000000-0000-0000-0000-000000000001';

-- Children: numbered on the base code, never stacked.
create temp table base as select id, batch_code from public.production_batches_v1 where client_request_id = 'req-1';
select is(
  (public.mint_production_batch_child_v1((select id from base), 'R', 'req-r1')).batch_code,
  (select batch_code || '-R1' from base), 'first rework is -R1');
select is(
  (public.mint_production_batch_child_v1((select id from base), 'R', 'req-r2')).batch_code,
  (select batch_code || '-R2' from base), 'second rework is -R2');
select is(
  (public.mint_production_batch_child_v1((select id from base), 'S', 'req-s1')).batch_code,
  (select batch_code || '-S1' from base), 'first split is -S1');
select is(
  (public.mint_production_batch_child_v1(
     (select id from public.production_batches_v1 where client_request_id = 'req-s1'), 'R', 'req-r3')).batch_code,
  (select batch_code || '-R3' from base), 'reworking a split child does not stack suffixes');
select is(
  (select parent_batch_id from public.production_batches_v1 where client_request_id = 'req-r3'),
  (select id from public.production_batches_v1 where client_request_id = 'req-s1'),
  'parent_batch_id records the split child it came from');
select is(
  (public.mint_production_batch_child_v1((select id from base), 'R', 'req-r1')).batch_code,
  (select batch_code || '-R1' from base), 'child replay is idempotent');
select throws_ok(
  $$ select public.mint_production_batch_child_v1((select id from base), 'X', 'req-bad') $$,
  'P0001', 'Child batch kind must be R (rework) or S (split)', 'only R and S exist');

-- Client-supplied codes.
select throws_ok(
  $$ select public.record_production_output('35000000-0000-0000-0000-000000000001', 5, 0, 'OAS-FU-261222-A-9999', 'corr-forge') $$,
  '23514', 'Batch code was not minted by Core for this job', 'a forged OAS code is rejected');
select throws_ok(
  $$ select public.record_production_output('35000000-0000-0000-0000-000000000001', 5, 0,
       (select batch_code from public.production_batches_v1 where client_request_id = 'req-2'), 'corr-other') $$,
  '23514', 'Batch code was not minted by Core for this job', 'a code minted for another job is rejected');
select lives_ok(
  $$ select public.record_production_output('35000000-0000-0000-0000-000000000001', 5, 0, (select batch_code from base), 'corr-ok') $$,
  'the minted code for this job is accepted');
select lives_ok(
  $$ select public.record_production_output('35000000-0000-0000-0000-000000000001', 1, 0, 'LEGACY-1', 'corr-legacy') $$,
  'free-text codes still work while require_minted_codes is false');

update public.production_batch_policy_v1 set require_minted_codes = true;
select throws_ok(
  $$ select public.record_production_output('35000000-0000-0000-0000-000000000001', 1, 0, 'LEGACY-2', 'corr-legacy-2') $$,
  '23514', 'Batch code was not minted by Core for this job', 'free-text codes are rejected once enforcement is on');
select throws_ok(
  $$ update public.production_jobs set batch_number = 'LEGACY-3' where id = '35000000-0000-0000-0000-000000000002' $$,
  '23514', 'Batch code was not minted by Core for this job', 'direct job writes are covered too');
select lives_ok(
  $$ select public.record_production_output('35000000-0000-0000-0000-000000000001', 1, 0, null, 'corr-null') $$,
  'output without a batch number is unchanged');

select is((select count(*)::int from public.production_job_outputs where job_id = '35000000-0000-0000-0000-000000000001'), 3,
  'rejected writes recorded nothing');

-- Append-only ledger.
select throws_ok(
  $$ update public.production_batches_v1 set batch_code = 'OAS-FU-000000-A-0000' where client_request_id = 'req-1' $$,
  'P0001', 'Production batch records are append-only', 'batch rows cannot be updated');
select throws_ok(
  $$ delete from public.production_batches_v1 where client_request_id = 'req-r3' $$,
  'P0001', 'Production batch records are append-only', 'batch rows cannot be deleted');

update public.production_shift_windows_v1
   set starts_at = ((clock_timestamp() at time zone 'Asia/Kolkata') - interval '2 hours')::time,
       ends_at = ((clock_timestamp() at time zone 'Asia/Kolkata') - interval '1 minute')::time
 where shift_code = 'A';
select matches(
  (public.mint_production_batch_v1('35000000-0000-0000-0000-000000000002', 'A', 'req-grace')).batch_code,
  '^OAS-FU-[0-9]{6}-A-[0-9]{4}$', 'minting works inside the grace period');
update public.production_shift_windows_v1 set grace_minutes = 0 where shift_code = 'A';
select throws_ok(
  $$ select public.mint_production_batch_v1('35000000-0000-0000-0000-000000000002', 'A', 'req-late') $$,
  'P0001', 'Shift A is not active now', 'minting is refused once the grace has passed');

select * from finish();
rollback;
