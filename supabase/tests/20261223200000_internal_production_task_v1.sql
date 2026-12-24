-- Contract for migration 20261223200000: an internal factory task is saved once as a
-- production job the department TV shows, never as a sales order.
begin;
select plan(23);

insert into auth.users (id, email)
select ('c2000000-0000-4000-8000-00000000000' || n)::uuid, 'task-' || n || '@example.invalid'
from generate_series(1, 5) n;
insert into public.users (id, email, role, is_active)
select ('c2000000-0000-4000-8000-00000000000' || n)::uuid, 'task-' || n || '@example.invalid', r, a
from (values (1, 'ADMIN', true), (2, 'operations_manager', true), (3, 'SALES_EXECUTIVE', true),
  (4, 'b2b_buyer', true), (5, 'ADMIN', false)) v(n, r, a);
insert into public.products (id, name, sku, category, hsn_code, base_price) values
  ('c2000000-0000-4000-8000-0000000000a1', 'Task one', 'TASK-1', 'Ready packs', '19059090', 100),
  ('c2000000-0000-4000-8000-0000000000a2', 'Task two', 'TASK-2', 'Ready packs', '19059090', 100);
create temp table orders_before as select count(*) n from public.orders;

create function pg_temp.act_as(n int) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object(
    'sub', 'c2000000-0000-4000-8000-00000000000' || n, 'role', 'authenticated')::text, true);
  select set_config('request.jwt.claim.sub', 'c2000000-0000-4000-8000-00000000000' || n, true);
  select set_config('request.jwt.claim.role', 'authenticated', true);
$$;
create function pg_temp.task(p int, dept text, qty numeric, kind text, k int) returns jsonb language sql as $$
  select public.create_internal_production_task_v1(('c2000000-0000-4000-8000-0000000000a' || p)::uuid, dept, qty, kind,
    ('c2000000-0000-4000-8000-0000000001' || lpad(k::text, 2, '0'))::uuid) $$;
grant execute on all functions in schema pg_temp to authenticated;

select ok(not has_function_privilege('anon', 'public.create_internal_production_task_v1(uuid,text,numeric,text,uuid)', 'EXECUTE'),
  'anon cannot create tasks');

set local role authenticated;
select pg_temp.act_as(1);
-- What Central sends today, to keep the reason for this function on record.
select throws_ok($$ insert into public.orders (status, sales_order_value, order_number, order_origin)
  values ('in_production', 0, 'OPS-TASK-1', 'central_operations') $$, null, null, 'a task saved as a sales order is refused');

select is(pg_temp.task(1, 'ARABIC_SWEETS', 12, 'standby', 1)->>'already_applied', 'false', 'an admin creates a task');
select is((select row(product_id, order_id, reservation_id, canonical_department, assigned_qty, priority, status, stage,
    internal_task_type, requested_by)::text from public.production_jobs
    where correlation_id = 'internal-task:c2000000-0000-4000-8000-000000000101'),
  '(c2000000-0000-4000-8000-0000000000a1,,,ARABIC_SWEETS,12,normal,pending,prep,standby,c2000000-0000-4000-8000-000000000001)',
  'it is a pending job for that department, with no order');
select is(pg_temp.task(1, 'ARABIC_SWEETS', 12, 'standby', 1)->>'already_applied', 'true', 'a retry reports the first result');
select is((select count(*)::int from public.production_jobs where internal_task_type is not null), 1, 'a retry does not add a second task');
select throws_ok($$ select pg_temp.task(1, 'ARABIC_SWEETS', 13, 'standby', 1) $$, '23505', 'INTERNAL_TASK_IDEMPOTENCY_CONFLICT', 'a key cannot be reused for another quantity');
select throws_ok($$ select pg_temp.task(1, 'BAKERY', 12, 'standby', 1) $$, '23505', 'INTERNAL_TASK_IDEMPOTENCY_CONFLICT', 'a key cannot be reused for another department');
select throws_ok($$ select pg_temp.task(1, 'Packaging Store', 1, 'standby', 2) $$, '22023', 'INTERNAL_TASK_DEPARTMENT_INVALID', 'a department without a production line is refused');
select throws_ok($$ select pg_temp.task(1, 'BAKERY', 0, 'standby', 2) $$, '22023', 'INTERNAL_TASK_QUANTITY_INVALID', 'zero is refused');
select throws_ok($$ select pg_temp.task(1, 'BAKERY', 'NaN', 'standby', 2) $$, '22023', 'INTERNAL_TASK_QUANTITY_INVALID', 'NaN is refused');
select throws_ok($$ select pg_temp.task(1, 'BAKERY', 1, 'customer', 2) $$, '22023', 'INTERNAL_TASK_TYPE_INVALID', 'customer work cannot be created here');
select throws_ok($$ select pg_temp.task(9, 'BAKERY', 1, 'standby', 2) $$, 'P0002', 'PRODUCT_NOT_FOUND', 'an unknown product is refused');

select pg_temp.act_as(2);
select is(pg_temp.task(2, 'bakery', 2.5, 'interdepartmental', 3)->>'department', 'BAKERY', 'a lowercase operations manager role is accepted');
select throws_ok($$ select pg_temp.task(1, 'ARABIC_SWEETS', 12, 'standby', 1) $$, '23505', 'INTERNAL_TASK_IDEMPOTENCY_CONFLICT', 'another person cannot reuse a key');

select pg_temp.act_as(3);
select throws_ok($$ select pg_temp.task(1, 'BAKERY', 1, 'standby', 4) $$, '42501', 'INTERNAL_TASK_ROLE_REQUIRED', 'sales staff cannot create tasks');
select pg_temp.act_as(4);
select throws_ok($$ select pg_temp.task(1, 'BAKERY', 1, 'standby', 4) $$, '42501', 'INTERNAL_TASK_ROLE_REQUIRED', 'buyers cannot create tasks');
select pg_temp.act_as(5);
select throws_ok($$ select pg_temp.task(1, 'BAKERY', 1, 'standby', 4) $$, '42501', 'INTERNAL_TASK_ROLE_REQUIRED', 'an inactive admin cannot create tasks');
reset role;

update public.production_departments set active = false where code = 'ARABIC_SWEETS';
select pg_temp.act_as(1);
select is(pg_temp.task(1, 'ARABIC_SWEETS', 12, 'standby', 1)->>'already_applied', 'true', 'a retry still reports its result after the department closes');
select throws_ok($$ select pg_temp.task(1, 'ARABIC_SWEETS', 12, 'standby', 5) $$, '22023', 'INTERNAL_TASK_DEPARTMENT_INVALID', 'a closed department takes no new task');

select is((select count(*)::int from public.production_jobs where internal_task_type is not null), 2, 'refused calls saved nothing');
select is((select count(*) from public.orders), (select n from orders_before), 'no sales order was created');
select is((select count(*)::int from public.audit_logs where action_type = 'internal_task_created'), 2, 'one audit entry per task');

select * from finish();
rollback;
