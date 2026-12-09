-- 20261209160000_floor_event_read_contracts
begin;
select plan(5);
select is((select target_at-started_at from public.packing_sla_clock_v1('ecommerce',now(),null)), interval '6 hours','e-commerce target');
select is((select due_at-started_at from public.packing_sla_clock_v1('ecommerce',now(),null)), interval '7 hours','e-commerce deadline');
select is((select due_at from public.packing_sla_clock_v1('b2b',now(),null)), null::timestamptz,'missing B2B commitment stays unavailable');
select is((select count(*) from public.floor_packing_ok_v1(null)),0::bigint,'no proof means no event');
select is((select count(*) from public.floor_ready_to_collect_v1(null)),0::bigint,'no proof means no event');
select * from finish();
rollback;
