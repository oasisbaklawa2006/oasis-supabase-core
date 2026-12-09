do $$
begin
  if to_regtype('public.packing_demand_bucket_v1') is null then
    create type public.packing_demand_bucket_v1 as enum ('wedding', 'ecommerce', 'b2b', 'adhoc');
  end if;
end;
$$;

-- Inputs represent verified source classifications. Unknown or conflicting
-- source records stay unresolved and cannot silently become ad hoc work.
create or replace function public.classify_packing_demand_v1(
  p_wedding boolean,
  p_ecommerce boolean,
  p_b2b boolean,
  p_buffer_replenishment boolean
)
returns public.packing_demand_bucket_v1
language sql
immutable
set search_path = ''
as $$
  select case when (p_wedding::int + p_ecommerce::int + p_b2b::int + p_buffer_replenishment::int) = 1 then
    case when p_wedding then 'wedding'
         when p_ecommerce then 'ecommerce'
         when p_b2b then 'b2b'
         when p_buffer_replenishment then 'adhoc'
    end::public.packing_demand_bucket_v1
  end
$$;

revoke all on function public.classify_packing_demand_v1(boolean, boolean, boolean, boolean)
  from public, anon, authenticated;
grant execute on function public.classify_packing_demand_v1(boolean, boolean, boolean, boolean)
  to authenticated, service_role;
