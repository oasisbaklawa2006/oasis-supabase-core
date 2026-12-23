-- Executing regression: migration 20261223180000_assign_order_number_null_scope_guard_v1

begin;
select plan(1);

select lives_ok($null_scope$
do $t$
declare
  v_company uuid := 'd8000000-0000-4000-8000-000000000011';
begin
  set local session_replication_role = replica;
  insert into public.companies(id, business_name, status)
  values (v_company, 'Null scope exec co', 'active') on conflict (id) do nothing;
  set local session_replication_role = default;

  begin
  insert into public.orders(
      id, company_id, order_origin, tracking_token, sales_order_value, advance_required, status
    ) values (
      'd8000000-0000-4000-8000-000000000021',
      v_company,
      'MANUAL',
      'fixture-token',
      100,
      0,
      'active'
    );
    raise exception 'NULL_SCOPE_ALLOCATOR_INSERT_UNEXPECTEDLY_SUCCEEDED';
  exception when others then
    if sqlerrm not like '%SALES_ORDER_CREATION_RPC_REQUIRED%' then
      raise;
    end if;
  end;
end;
$t$;
$null_scope$, 'null-scope guard blocks unscoped runtime order insert paths');

select * from finish();
rollback;