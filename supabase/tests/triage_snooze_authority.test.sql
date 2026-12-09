-- 20261209150000_triage_snooze_authority
begin;
select plan(5);
select ok(not has_table_privilege('authenticated','public.ops_triage_items','INSERT'), 'client cannot mint triage evidence');
select ok(not has_table_privilege('authenticated','public.ops_triage_snoozes','UPDATE'), 'client cannot extend snooze directly');
select ok(not has_function_privilege('anon','public.snooze_ops_triage_item_v1(uuid,timestamptz)','EXECUTE'), 'anonymous snooze denied');
select throws_ok($$select public.snooze_ops_triage_item_v1(null,now())$$,'42501','TRIAGE_FORBIDDEN','missing actor denied');
select is((select count(*) from public.list_my_ops_triage_snoozes_v1()),0::bigint,'missing actor receives no rows');
select * from finish();
rollback;
