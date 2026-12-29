-- Contract test for supabase/migrations/20261231000000_product_photo_ai_budget_v1.sql
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(25);

insert into auth.users (id, email) values
  ('7b000000-0000-4000-8000-000000000001', 'photo-staff@example.test'),
  ('7b000000-0000-4000-8000-000000000002', 'photo-buyer@example.test')
on conflict do nothing;
insert into public.users (id, email, role, is_active) values
  ('7b000000-0000-4000-8000-000000000001', 'photo-staff@example.test', 'ADMIN', true),
  ('7b000000-0000-4000-8000-000000000002', 'photo-buyer@example.test', 'BUYER', true)
on conflict (id) do update set role = excluded.role, is_active = excluded.is_active;
insert into public.products (id, name, category, sku, hsn_code) values ('7c000000-0000-4000-8000-000000000001', 'Photo test product', 'Baklawa', 'PHOTO-AI-TEST', '21069099');

create function pg_temp.reserve(p_actor uuid default '7b000000-0000-4000-8000-000000000001', p_ops text[] default array['lighting_balance'],
  p_hash text default repeat('a', 64), p_product uuid default '7c000000-0000-4000-8000-000000000001')
returns jsonb language sql as $$ select public.reserve_product_photo_ai_v1(p_actor, p_product, p_ops, p_hash) $$;

select ok(not has_function_privilege('anon', 'public.reserve_product_photo_ai_v1(uuid,uuid,text[],text)', 'execute')
  and not has_function_privilege('authenticated', 'public.reserve_product_photo_ai_v1(uuid,uuid,text[],text)', 'execute'), 'only the server can reserve');
select ok(not has_function_privilege('anon', 'public.settle_product_photo_ai_v1(uuid,integer,integer,text,text,text)', 'execute')
  and not has_function_privilege('authenticated', 'public.settle_product_photo_ai_v1(uuid,integer,integer,text,text,text)', 'execute'), 'only the server can settle');
select ok(has_function_privilege('service_role', 'public.reserve_product_photo_ai_v1(uuid,uuid,text[],text)', 'execute')
  and has_function_privilege('service_role', 'public.settle_product_photo_ai_v1(uuid,integer,integer,text,text,text)', 'execute'), 'the server can do both');
select ok(not has_table_privilege('authenticated', 'public.product_photo_ai_requests_v1', 'select')
  and not has_table_privilege('service_role', 'public.product_photo_ai_policy_v1', 'update'), 'no direct table access, so no caller can raise a limit');

select is((select enabled from public.product_photo_ai_policy_v1), true, 'switched on by 20261231050000');
update public.product_photo_ai_policy_v1 set enabled = false;
select is(pg_temp.reserve(), '{"refused": "disabled"}'::jsonb, 'nothing is reserved while photo AI is off');
select throws_ok($$update public.product_photo_ai_policy_v1 set company_month_micro_usd = 25000001$$, '23514', null, 'the monthly ceiling cannot be raised in place');
update public.product_photo_ai_policy_v1 set enabled = true;

select is(pg_temp.reserve('7b000000-0000-4000-8000-000000000002')->>'refused', 'forbidden', 'a buyer cannot use it');
select is(pg_temp.reserve(p_ops => array['replace_logo'])->>'refused', 'invalid', 'an operation that changes the product is refused');
select is(pg_temp.reserve(p_ops => array[]::text[])->>'refused', 'invalid', 'an empty request is refused');
select is(pg_temp.reserve(p_hash => 'nope')->>'refused', 'invalid', 'the original photo must be identified');
select is(pg_temp.reserve(p_product => '7c000000-0000-4000-8000-0000000000ff')->>'refused', 'invalid', 'an unknown product is refused');
select is((select count(*) from public.product_photo_ai_requests_v1), 0::bigint, 'a refused request holds no money');

create temporary table photo_run on commit drop as select pg_temp.reserve() as r;
select is((select r->>'model' from photo_run), 'gemini-nano-banana-3', 'the approved model comes from the policy');
-- 4,000 input tokens at $1.50 per million plus 4,096 output tokens at $30 per million.
select is((select reserved_micro_usd from public.product_photo_ai_requests_v1), 128880, 'the worst case is held first: $0.128880');

-- Worked example: 1,300 input and 1,680 output tokens = 1,950 + 50,400 micro-USD.
select is(public.settle_product_photo_ai_v1((select (r->>'id')::uuid from photo_run), 1300, 1680, 'gemini-nano-banana-3', repeat('b', 64), 'response-1')->>'charged_micro_usd',
  '52350', 'verified usage is charged: $0.052350');
select is(public.settle_product_photo_ai_v1((select (r->>'id')::uuid from photo_run), 9, 9, 'gemini-nano-banana-3', null, null)->>'charged_micro_usd',
  '52350', 'settling twice changes nothing');

truncate photo_run; insert into photo_run select pg_temp.reserve();
select is(public.settle_product_photo_ai_v1((select (r->>'id')::uuid from photo_run), null, null, null, null, null)->>'charged_micro_usd',
  '128880', 'an unclear answer keeps the full hold');

truncate photo_run; insert into photo_run select pg_temp.reserve();
select is(pg_temp.reserve()->>'refused', 'limit', 'the fourth request in a minute is refused');

update public.product_photo_ai_requests_v1 set created_at = created_at - interval '2 minutes';
update public.product_photo_ai_policy_v1 set company_day_micro_usd = 438989;
select is(pg_temp.reserve()->>'refused', 'limit', 'a request that would pass the company day limit by one micro-dollar is refused');
update public.product_photo_ai_policy_v1 set company_day_micro_usd = 438990;
select is(pg_temp.reserve()->>'refused', null, 'one that reaches it exactly is allowed');
update public.product_photo_ai_requests_v1 set created_at = created_at - interval '1 day';
select is(pg_temp.reserve()->>'refused', null, 'yesterday does not count against today');

-- A different model cannot be priced, so it is held in full and the module switches itself off.
select is(public.settle_product_photo_ai_v1((select id from public.product_photo_ai_requests_v1 where status = 'reserved' order by created_at desc limit 1),
  1300, 1680, 'some-other-model', null, null)->>'charged_micro_usd', '128880', 'another model keeps the full hold');
select is((select enabled from public.product_photo_ai_policy_v1), false, 'and photo AI switches itself off');
select is((select disabled_reason from public.product_photo_ai_policy_v1), 'model_mismatch', 'with the reason recorded');

select * from finish();
rollback;
