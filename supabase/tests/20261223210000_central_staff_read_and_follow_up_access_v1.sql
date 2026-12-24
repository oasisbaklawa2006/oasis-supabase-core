-- Contract for migration 20261223210000: Central staff can read the dispatch/assembly
-- records their policies already allow, and can save the four small updates that were
-- silently ignored, without gaining any wider write.
begin;
select plan(41);

insert into auth.users (id, email)
select ('c2100000-0000-4000-8000-00000000000' || n)::uuid, 'access-' || n || '@example.invalid'
from generate_series(1, 9) n;
insert into public.companies (id, business_name, status) values
  ('c2100000-0000-4000-8000-0000000000c1', 'Access fixture one', 'active'),
  ('c2100000-0000-4000-8000-0000000000c2', 'Access fixture two', 'active');
insert into public.users (id, email, role, is_active, company_id)
select ('c2100000-0000-4000-8000-00000000000' || n)::uuid, 'access-' || n || '@example.invalid', r, a, c::uuid
from (values
  (1, 'SUPER_ADMIN', true, null), (2, 'DISPATCH_MANAGER', true, null), (3, 'HOD_ASSEMBLY', true, null),
  (4, 'SALES_EXECUTIVE', true, null), (5, 'SALES_EXECUTIVE', true, null), (6, 'FINANCE_EXEC', true, null),
  (7, 'b2b_buyer', true, 'c2100000-0000-4000-8000-0000000000c1'), (8, 'ADMIN', false, null),
  (9, 'finance_head', true, null)
) v(n, r, a, c)
on conflict (id) do update
  set role = excluded.role, is_active = excluded.is_active, company_id = excluded.company_id;
update public.companies set account_manager_id = 'c2100000-0000-4000-8000-000000000004'
where id = 'c2100000-0000-4000-8000-0000000000c1';

insert into public.client_interactions (id, company_id, notes, follow_up_date) values
  ('c2100000-0000-4000-8000-0000000000a1', 'c2100000-0000-4000-8000-0000000000c1', 'one', date '2026-12-24'),
  ('c2100000-0000-4000-8000-0000000000a2', 'c2100000-0000-4000-8000-0000000000c2', 'two', date '2026-12-24');
insert into public.notifications (id, user_id, company_id, message, is_read) values
  ('c2100000-0000-4000-8000-0000000000b1', 'c2100000-0000-4000-8000-000000000002', null, 'own', false),
  ('c2100000-0000-4000-8000-0000000000b2', 'c2100000-0000-4000-8000-000000000003', null, 'other person', false),
  ('c2100000-0000-4000-8000-0000000000b3', null, 'c2100000-0000-4000-8000-0000000000c1', 'company one', false),
  ('c2100000-0000-4000-8000-0000000000b4', null, 'c2100000-0000-4000-8000-0000000000c2', 'company two', false);
insert into public.notification_outbox (id, message_body, channel, status, recipient_email) values
  ('c2100000-0000-4000-8000-0000000000d1', 'pending', 'email', 'pending', 'a@example.invalid'),
  ('c2100000-0000-4000-8000-0000000000d2', 'sent', 'email', 'sent', 'a@example.invalid'),
  ('c2100000-0000-4000-8000-0000000000d3', 'pending', 'email', 'pending', 'a@example.invalid');

create function pg_temp.act_as(n int) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object(
    'sub', 'c2100000-0000-4000-8000-00000000000' || n, 'role', 'authenticated')::text, true);
  select set_config('request.jwt.claim.sub', 'c2100000-0000-4000-8000-00000000000' || n, true);
$$;
-- Rows a statement changes for the current account; -1 when the database refuses it.
create function pg_temp.changed(q text) returns int language plpgsql as $$
declare n int;
begin
  execute q;
  get diagnostics n = row_count;
  return n;
exception when insufficient_privilege then return -1;
end $$;
grant execute on function pg_temp.act_as(int), pg_temp.changed(text) to authenticated;

-- 1. Dispatch and assembly reads
select ok(has_table_privilege('authenticated', 'public.' || t, 'SELECT'), t || ': signed-in staff can reach the policy')
from unnest(array['b2b_dispatch_packing_list_versions','b2b_dispatch_carton_items','b2b_dispatch_events',
  'b2b_dispatch_product_scan_events','b2b_dispatch_residual_closures','b2b_assembly_handovers']) t;
select ok(not has_table_privilege('anon', 'public.' || t, 'SELECT'), t || ': anonymous callers cannot read')
from unnest(array['b2b_dispatch_packing_list_versions','b2b_dispatch_carton_items','b2b_dispatch_events',
  'b2b_dispatch_product_scan_events','b2b_dispatch_residual_closures','b2b_assembly_handovers']) t;
select ok((select relrowsecurity from pg_class where oid = ('public.' || t)::regclass), t || ': row security stays on')
from unnest(array['b2b_dispatch_packing_list_versions','b2b_dispatch_carton_items','b2b_dispatch_events',
  'b2b_dispatch_product_scan_events','b2b_dispatch_residual_closures','b2b_assembly_handovers']) t;

set local role authenticated;

-- 2. CRM follow-up date
select pg_temp.act_as(4);
select is(pg_temp.changed($$update public.client_interactions set follow_up_date = '2026-12-31' where id = 'c2100000-0000-4000-8000-0000000000a1'$$),
  1, 'account manager moves the follow-up date');
select is(pg_temp.changed($$update public.client_interactions set follow_up_date = null where id = 'c2100000-0000-4000-8000-0000000000a2'$$),
  0, 'account manager cannot touch another company');
select is(pg_temp.changed($$update public.client_interactions set notes = 'rewritten' where id = 'c2100000-0000-4000-8000-0000000000a1'$$),
  -1, 'the recorded note cannot be rewritten');
select pg_temp.act_as(5);
select is(pg_temp.changed($$update public.client_interactions set follow_up_date = null where id = 'c2100000-0000-4000-8000-0000000000a1'$$),
  0, 'another sales executive cannot change it');
select pg_temp.act_as(8);
select is(pg_temp.changed($$update public.client_interactions set follow_up_date = null where id = 'c2100000-0000-4000-8000-0000000000a1'$$),
  0, 'a deactivated admin cannot change it');
select pg_temp.act_as(1);
select is(pg_temp.changed($$update public.client_interactions set follow_up_date = null where id = 'c2100000-0000-4000-8000-0000000000a2'$$),
  1, 'an admin clears any follow-up date');

-- 3. Notifications
select pg_temp.act_as(2);
select is(pg_temp.changed($$update public.notifications set is_read = true where id = 'c2100000-0000-4000-8000-0000000000b1'$$),
  1, 'staff mark their own notification read');
select is(pg_temp.changed($$update public.notifications set is_read = true where id = 'c2100000-0000-4000-8000-0000000000b2'$$),
  0, 'staff cannot mark a colleague''s notification read');
select is(pg_temp.changed($$update public.notifications set is_read = true where id = 'c2100000-0000-4000-8000-0000000000b3'$$),
  0, 'staff cannot mark a customer notice read');
select is(pg_temp.changed($$update public.notifications set message = 'x' where id = 'c2100000-0000-4000-8000-0000000000b1'$$),
  -1, 'the message cannot be rewritten');
select pg_temp.act_as(7);
select is(pg_temp.changed($$update public.notifications set is_read = true where id = 'c2100000-0000-4000-8000-0000000000b3'$$),
  0, 'a buyer cannot clear a shared company notice for colleagues');
select is(pg_temp.changed($$update public.notifications set is_read = true where id = 'c2100000-0000-4000-8000-0000000000b4'$$),
  0, 'a buyer cannot reach another company');

-- 4. Advance-payment notice
select pg_temp.act_as(6);
select is(pg_temp.changed($$insert into public.notifications (company_id, type, message) values ('c2100000-0000-4000-8000-0000000000c1', 'payment_request', 'x')$$),
  1, 'finance executive records the advance-payment notice');
select is(pg_temp.changed($$insert into public.notifications (company_id, type, message) values ('c2100000-0000-4000-8000-0000000000c1', 'order_update', 'x')$$),
  -1, 'finance executive cannot record any other notice');
select is(pg_temp.changed($$insert into public.notifications (type, message) values ('payment_request', 'x')$$),
  -1, 'the notice needs a company');
select pg_temp.act_as(9);
select is(pg_temp.changed($$insert into public.notifications (company_id, type, message) values ('c2100000-0000-4000-8000-0000000000c1', 'payment_request', 'x')$$),
  1, 'finance head records it too, whatever the role casing');
select pg_temp.act_as(4);
select is(pg_temp.changed($$insert into public.notifications (company_id, type, message) values ('c2100000-0000-4000-8000-0000000000c1', 'payment_request', 'x')$$),
  -1, 'sales cannot record a payment request');

-- 5. Outbox failure
select pg_temp.act_as(1);
select is(pg_temp.changed($$update public.notification_outbox set status = 'failed', error_log = 'x' where id = 'c2100000-0000-4000-8000-0000000000d1'$$),
  1, 'an admin records a failed email');
select is(pg_temp.changed($$update public.notification_outbox set status = 'failed' where id = 'c2100000-0000-4000-8000-0000000000d2'$$),
  0, 'a sent email cannot be turned into a failure');
select is(pg_temp.changed($$update public.notification_outbox set message_body = 'x' where id = 'c2100000-0000-4000-8000-0000000000d1'$$),
  -1, 'the queued message cannot be rewritten');
select pg_temp.act_as(2);
select is(pg_temp.changed($$update public.notification_outbox set status = 'failed' where id = 'c2100000-0000-4000-8000-0000000000d3'$$),
  0, 'other staff cannot change the outbox');
select pg_temp.act_as(1);
select is(pg_temp.changed($$update public.notification_outbox set status = 'failed' where id = 'c2100000-0000-4000-8000-0000000000d3'$$),
  1, 'that email was still pending: an admin can record its failure');

-- Reads through the policies, with an account that may and one that may not
select pg_temp.act_as(2);
select lives_ok($$select 1 from public.b2b_dispatch_packing_list_versions, public.b2b_dispatch_carton_items limit 1$$, 'dispatch can load packing lists and carton items');

select * from finish();
rollback;
