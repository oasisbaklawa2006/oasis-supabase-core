-- Contract test for supabase/migrations/20261223220100_order_tracking_token_default_v1.sql
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(2);

select lives_ok(
  $$insert into public.orders (id, status, order_origin) values ('7a000000-0000-4000-8000-000000000001', 'draft', 'MANUAL')$$,
  'an order saved without a tracking token gets one instead of failing');
select matches((select tracking_token from public.orders where id = '7a000000-0000-4000-8000-000000000001'),
  '^[0-9a-f]{32}$', 'the token is 16 random bytes in hex');

select * from finish();
rollback;
