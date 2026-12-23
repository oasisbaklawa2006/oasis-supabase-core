-- Contract + executing guard for migration 20261223180000_assign_order_number_null_scope_guard_v1

select plan(2);

select ok(
  pg_get_functiondef('public.assign_order_number_on_insert()'::regprocedure)
    like '%v_authority IS NULL OR v_authority NOT IN%',
  'assign_order_number_on_insert rejects NULL creation scope before allocator'
);

select throws_ok(
  $exec$
  do $t$
  declare
    v_company uuid := 'd8000000-0000-4000-8000-000000000010';
  begin
    set local session_replication_role = replica;
    insert into public.companies(id, business_name, status)
    values (v_company, 'Null scope guard co', 'active') on conflict (id) do nothing;
    set local session_replication_role = default;
    insert into public.orders(
      id, company_id, order_origin, tracking_token, sales_order_value, advance_required, status
    ) values (
      'd8000000-0000-4000-8000-000000000020',
      v_company,
      'MANUAL',
      'null-scope-token',
      100,
      0,
      'active'
    );
  end;
  $t$;
  $exec$,
  '42501',
  'SALES_ORDER_CREATION_RPC_REQUIRED',
  'unscoped orders INSERT without order_number is refused'
);

select * from finish();