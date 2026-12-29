begin;
-- Behavioral coverage for 20261231040000_production_wastage_only_v1.sql.
select plan(8);

insert into public.users (id, role) values
  ('71000000-0000-0000-0000-000000000001', 'PROD_ARABIC'),
  ('71000000-0000-0000-0000-000000000002', 'SALES_REP');

insert into public.products (id, name, category, sku, hsn_code, production_department) values
  ('72000000-0000-0000-0000-000000000001', 'Test Waste Tray', 'sweets', 'WASTE-TRAY', '1905', 'arabic_sweets');

select ok(
  not has_function_privilege('anon', 'public.log_production_wastage_v1(uuid,text,numeric,text,text)', 'execute'),
  'anonymous callers cannot record wastage'
);

select set_config('request.jwt.claims', json_build_object('sub', '71000000-0000-0000-0000-000000000002', 'role', 'authenticated')::text, true);
set local role authenticated;
select throws_ok(
  $$ select public.log_production_wastage_v1('72000000-0000-0000-0000-000000000001', 'ARABIC_SWEETS', 1, 'Trimming', 'corr-waste-sales') $$,
  '42501', null, 'a sales account cannot record production wastage'
);
reset role;

select set_config('request.jwt.claims', json_build_object('sub', '71000000-0000-0000-0000-000000000001', 'role', 'authenticated')::text, true);
set local role authenticated;

select throws_like(
  $$ select public.log_production_wastage_v1('72000000-0000-0000-0000-000000000001', 'ARABIC_SWEETS', 1, '  ', 'corr-waste-noreason') $$,
  '%reason is required%', 'a reason is required'
);
select throws_like(
  $$ select public.log_production_wastage_v1('72000000-0000-0000-0000-000000000001', 'ARABIC_SWEETS', 'NaN', 'Trimming', 'corr-waste-nan') $$,
  '%must be positive%', 'a quantity that is not a number is refused'
);
select lives_ok(
  $$ select public.log_production_wastage_v1('72000000-0000-0000-0000-000000000001', 'ARABIC_SWEETS', 1.25, 'Burnt or over-baked', 'corr-waste-1') $$,
  'wastage with nothing made is saved'
);
select public.log_production_wastage_v1('72000000-0000-0000-0000-000000000001', 'ARABIC_SWEETS', 1.25, 'Burnt or over-baked', 'corr-waste-1');
reset role;

select results_eq(
  $$ select o.produced_qty, o.wasted_qty, j.status, j.assigned_qty
     from public.production_job_outputs o join public.production_jobs j on j.id = o.job_id
     where j.product_id = '72000000-0000-0000-0000-000000000001' $$,
  $$ values (0::numeric, 1.25::numeric, 'rejected'::text, 0::numeric) $$,
  'a retry records it once, under a closed job that asks for nothing'
);

-- A job that lost a batch and remade it can still be finished.
insert into public.production_jobs (id, product_id, department, assigned_qty, priority, status, stage)
values ('73000000-0000-0000-0000-000000000001', '72000000-0000-0000-0000-000000000001', 'ARABIC_SWEETS', 10, 'normal', 'in_production', 'processing');
insert into public.production_job_outputs (job_id, produced_qty, wasted_qty, correlation_id)
values ('73000000-0000-0000-0000-000000000001', 10, 4, 'corr-remake');

set local role authenticated;
select lives_ok(
  $$ select public.declare_production_ready('73000000-0000-0000-0000-000000000001', 'corr-remake-ready') $$,
  'wastage no longer counts against the over-production limit'
);
reset role;

insert into public.production_jobs (id, product_id, department, assigned_qty, priority, status, stage)
values ('73000000-0000-0000-0000-000000000002', '72000000-0000-0000-0000-000000000001', 'ARABIC_SWEETS', 10, 'normal', 'in_production', 'processing');
insert into public.production_job_outputs (job_id, produced_qty, wasted_qty, correlation_id)
values ('73000000-0000-0000-0000-000000000002', 12, 0, 'corr-over');

set local role authenticated;
select throws_like(
  $$ select public.declare_production_ready('73000000-0000-0000-0000-000000000002', 'corr-over-ready') $$,
  '%exceeds assigned quantity tolerance%', 'over-production is still refused'
);
reset role;

select finish();
rollback;
