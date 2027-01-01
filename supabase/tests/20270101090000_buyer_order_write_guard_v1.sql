-- Contract for migration 20270101090000_buyer_order_write_guard_v1.sql.
begin;
select plan(5);

select ok(
  not exists(select 1 from pg_policies where schemaname='public' and tablename='order_items'
             and policyname in ('Buyers update own order_items','Buyers delete own order_items')),
  'buyers have no direct order line update or delete policy'
);

select ok(
  (select with_check not ilike '%company_id%' from pg_policies
    where schemaname='public' and tablename='order_items' and policyname='Buyers insert own order_items'),
  'order line insert has no buyer branch'
);

select ok(
  exists(select 1 from pg_trigger t join pg_proc p on p.oid=t.tgfoid
          where t.tgrelid='public.orders'::regclass and t.tgname='aa_guard_buyer_order_direct_write'
            and not p.prosecdef),
  'buyer order column guard is attached and runs as the caller'
);

select ok(
  exists(select 1 from pg_trigger where tgrelid='public.order_items'::regclass and tgname='trg_audit_order_item_fulfilment'),
  'order line fulfilment changes are audited'
);

select ok(
  exists(select 1 from pg_trigger where tgrelid='public.orders'::regclass and tgname='trg_audit_order_fulfilment'),
  'order dispatch date changes are audited'
);

select * from finish();
rollback;
