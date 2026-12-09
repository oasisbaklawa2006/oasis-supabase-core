-- Contract tests for 20261209130000_packing_demand_bucket_contract.
begin;
select plan(8);
select is(public.classify_packing_demand_v1(true,false,false,false)::text, 'wedding', 'wedding');
select is(public.classify_packing_demand_v1(false,true,false,false)::text, 'ecommerce', 'ecommerce');
select is(public.classify_packing_demand_v1(false,false,true,false)::text, 'b2b', 'b2b');
select is(public.classify_packing_demand_v1(false,false,false,true)::text, 'adhoc', 'ad hoc buffer');
select is(public.classify_packing_demand_v1(true,true,false,false)::text, null::text, 'conflicting evidence');
select is(public.classify_packing_demand_v1(false,false,false,false)::text, null::text, 'unclassified');
select is(public.classify_packing_demand_v1(false,true,null,false)::text, null::text, 'incomplete evidence');
select ok(not has_function_privilege('anon','public.classify_packing_demand_v1(boolean,boolean,boolean,boolean)','EXECUTE'),
  'anonymous calls denied');
select * from finish();
rollback;
