-- Contract test for 20270102130000_dispatch_handoff_staff_read_v1
begin;
select plan(12);

select ok(has_table_privilege('authenticated', 'public.' || t, 'select'), t || ': signed-in users can select')
  from unnest(array['b2b_dispatch_handoffs','b2b_dispatch_handoff_lines','b2b_dispatch_load_scans','b2b_dispatch_quality_checks']) t;
select ok(not has_table_privilege('anon', 'public.' || t, 'select'), t || ': anonymous cannot select')
  from unnest(array['b2b_dispatch_handoffs','b2b_dispatch_handoff_lines','b2b_dispatch_load_scans','b2b_dispatch_quality_checks']) t;
select ok((select relrowsecurity from pg_class where oid = ('public.' || t)::regclass), t || ': row security stays on')
  from unnest(array['b2b_dispatch_handoffs','b2b_dispatch_handoff_lines','b2b_dispatch_load_scans','b2b_dispatch_quality_checks']) t;

select * from finish();
rollback;
