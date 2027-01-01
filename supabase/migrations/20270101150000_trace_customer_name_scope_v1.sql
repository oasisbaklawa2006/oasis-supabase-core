-- Release audit follow-up: kitchen and other non-shipment staff could still read
-- customer names from Trace's own copy of orders, cartons, packing lists and
-- proforma invoices. The owner chose (1 January 2027) that gate and dispatch
-- keep names and kitchen screens do not. Rows are now limited to the roles that
-- may read companies, plus gate security and packing.

create or replace function public.trace_customer_rows_readable_v1()
returns boolean
language sql
stable
set search_path = pg_catalog, public
as $$
  select public.staff_read_scope_v1('companies')
    or upper(coalesce(public.get_user_role(auth.uid()),''))
       in ('GATE_SECURITY','SECURITY_CONTROL','PACKING_SUPERVISOR','INVENTORY_MANAGER')
$$;

revoke all on function public.trace_customer_rows_readable_v1() from public, anon;
grant execute on function public.trace_customer_rows_readable_v1() to authenticated, service_role;

do $$
declare t text;
begin
  foreach t in array array['ols_orders_cache','ols_cartons','ols_dpl_documents','ols_finance_pi'] loop
    execute format('drop policy if exists trace_internal_read on public.%I', t);
    execute format(
      'create policy trace_internal_read on public.%I for select to authenticated using (public.is_internal_staff(auth.uid()) and public.trace_customer_rows_readable_v1())', t);
  end loop;
end $$;
