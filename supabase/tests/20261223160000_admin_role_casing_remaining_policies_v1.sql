-- Contract for migration 20261223160000: admins of either role casing pass the
-- remaining admin policies; deactivated admins, other staff and buyers do not.
begin;
select plan(24);

insert into auth.users (id, email)
select ('c1600000-0000-4000-8000-00000000000' || n)::uuid, 'casing-' || n || '@example.invalid'
from generate_series(1, 8) n;
insert into public.users (id, email, role, is_active)
select ('c1600000-0000-4000-8000-00000000000' || n)::uuid, 'casing-' || n || '@example.invalid', r, a
from (values
  (1, 'SUPER_ADMIN', true), (2, 'super_admin', true), (3, 'ADMIN', true), (4, 'admin', true),
  (5, 'ADMIN', false), (6, 'GATE_SECURITY', true), (7, 'b2b_buyer', true), (8, 'finance_head', true)
) v(n, r, a);

insert into public.companies (id, business_name) values
  ('c1600000-0000-4000-8000-0000000000c1', 'Casing fixture');
insert into public.client_interactions (company_id, notes) values
  ('c1600000-0000-4000-8000-0000000000c1', 'casing');
insert into public.inward_material_advice (company_id, status) values
  ('c1600000-0000-4000-8000-0000000000c1', 'at_gate');
insert into public.audit_logs (action_type, module_name) values ('casing_probe', 'test');

create function pg_temp.act_as(n int) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object(
    'sub', 'c1600000-0000-4000-8000-00000000000' || n, 'role', 'authenticated')::text, true);
  select set_config('request.jwt.claim.sub', 'c1600000-0000-4000-8000-00000000000' || n, true);
$$;
-- Names of the writes that row security accepts for the current account. Each
-- write is undone; any error other than an RLS refusal fails the test.
create function pg_temp.allowed_writes() returns text[] language plpgsql as $$
declare w record; ok text[] := '{}';
begin
  for w in select * from (values
    ('alerts', 'insert into public.system_alerts (message) values (''x'')'),
    ('interactions', 'insert into public.client_interactions (company_id, notes) values (''c1600000-0000-4000-8000-0000000000c1'', ''x'')'),
    ('notifications', 'insert into public.notifications (message) values (''x'')'),
    ('order_history', 'insert into public.order_status_history (new_status) values (''x'')'),
    ('outbox', 'insert into public.notification_outbox (message_body, channel) values (''x'', ''push'')'),
    ('packing', 'insert into public.packing_lists (packed_quantity) values (1)'),
    ('realtime', 'insert into public.realtime_subscription_contracts (table_name, owning_application) values (''casing_probe'', ''x'')'),
    ('settings', 'insert into public.app_settings (setting_key) values (''casing_probe'')')
  ) v(name, q) order by name loop
    begin
      execute w.q;
      raise exception 'undo' using errcode = 'ZZ001';
    exception
      when sqlstate 'ZZ001' then ok := ok || w.name;
      when insufficient_privilege then null;
    end;
  end loop;
  return ok;
end $$;
grant execute on function pg_temp.act_as(int), pg_temp.allowed_writes() to authenticated;

select is(
  (select count(*)::int from pg_policies
   where schemaname = 'public' and tablename <> 'product_tag_mapping'
     and coalesce(qual, '') || coalesce(with_check, '') ~ 'get_user_role\(auth\.uid\(\)\) = (ANY \(ARRAY\[)?''[a-z]'
     and tablename <> 'order_payments'),
  0, 'no policy compares get_user_role() with lower-case names');

set local role authenticated;

create temp table everything as select array['alerts','interactions','notifications','order_history',
  'outbox','packing','realtime','settings']::text[] as names;

select pg_temp.act_as(1);
select is(pg_temp.allowed_writes(), (select names from everything), 'SUPER_ADMIN passes every admin write');
select is((select count(*)::int from public.audit_logs where action_type = 'casing_probe'), 1, 'SUPER_ADMIN reads audit logs');
select is((select count(*)::int from public.client_interactions where notes = 'casing'), 1, 'SUPER_ADMIN reads client interactions');
select is((select count(*)::int from public.inward_material_advice where company_id = 'c1600000-0000-4000-8000-0000000000c1'), 1, 'SUPER_ADMIN reads inward advice');
select pg_temp.act_as(2);
select is(pg_temp.allowed_writes(), (select names from everything), 'super_admin passes every admin write');
select pg_temp.act_as(3);
select is(pg_temp.allowed_writes(), (select names from everything), 'ADMIN passes every admin write');
select is((select count(*)::int from public.audit_logs where action_type = 'casing_probe'), 1, 'ADMIN reads audit logs');
select throws_ok($$ insert into public.app_settings (setting_key) values ('wa_otp_probe') $$, '42501', null, 'admins still cannot write OTP settings');
select throws_ok($$ insert into public.storage_bucket_contracts (bucket_id, classification, owning_application, write_authority, path_convention)
  values ('casing_probe', 'private_internal', 'x', 'x', 'x') $$, '42501', null, 'ADMIN cannot manage storage contracts');
select pg_temp.act_as(4);
select is(pg_temp.allowed_writes(), (select names from everything), 'admin passes every admin write');

select pg_temp.act_as(5);
select is(pg_temp.allowed_writes(), '{}'::text[], 'deactivated admin passes no admin write');
select is((select count(*)::int from public.audit_logs where action_type = 'casing_probe'), 0, 'deactivated admin cannot read audit logs');
select is((select count(*)::int from public.client_interactions where notes = 'casing'), 0, 'deactivated admin cannot read client interactions');

select pg_temp.act_as(6);
select is(pg_temp.allowed_writes(), '{}'::text[], 'other staff pass no admin write');
select is((select count(*)::int from public.audit_logs where action_type = 'casing_probe'), 0, 'other staff cannot read audit logs');
select is((select count(*)::int from public.client_interactions where notes = 'casing'), 0, 'other staff cannot read client interactions');
select is((select count(*)::int from public.inward_material_advice where company_id = 'c1600000-0000-4000-8000-0000000000c1'), 0, 'other staff cannot read inward advice');

select pg_temp.act_as(7);
select is(pg_temp.allowed_writes(), '{}'::text[], 'buyer passes no admin write');
select is((select count(*)::int from public.inward_material_advice where company_id = 'c1600000-0000-4000-8000-0000000000c1'), 0, 'buyer cannot read inward advice');

select pg_temp.act_as(8);
select is(pg_temp.allowed_writes(), '{}'::text[], 'finance head passes no admin write');
select is((select count(*)::int from public.client_interactions where notes = 'casing'), 1, 'finance head reads client interactions');
select is((select count(*)::int from public.inward_material_advice where company_id = 'c1600000-0000-4000-8000-0000000000c1'), 1, 'finance head reads inward advice');

reset role;
insert into storage.buckets (id, name) values ('casing_probe', 'casing_probe');
set local role authenticated;
select pg_temp.act_as(1);
select lives_ok($$ insert into public.storage_bucket_contracts (bucket_id, classification, owning_application, write_authority, path_convention)
  values ('casing_probe', 'private_internal', 'x', 'x', 'x') $$, 'SUPER_ADMIN manages storage contracts');

reset role;
select * from finish();
rollback;
