-- Contract for migration 20261223140300_admin_parser_draft_creation_scope_v1.sql.

begin;
select plan(3);

select ok(
  pg_get_functiondef('public.admin_create_parser_order_draft_atomic_v1(uuid,text,text,text,text,numeric,numeric,boolean,boolean,uuid,jsonb)'::regprocedure)
    like '%ADMIN_PARSER_DRAFT%'
    and pg_get_functiondef('public.admin_create_parser_order_draft_atomic_v1(uuid,text,text,text,text,numeric,numeric,boolean,boolean,uuid,jsonb)'::regprocedure)
    like '%sales_order_creation_scopes%',
  'admin parser draft RPC opens the governed SO creation scope'
);

select ok(
  pg_get_functiondef('public.assign_order_number_on_insert()'::regprocedure)
    like '%ADMIN_PARSER_DRAFT%',
  'SO assignment trigger accepts admin parser draft authority'
);

select ok(
  coalesce((
    select pg_get_constraintdef(oid) like '%ADMIN_PARSER_DRAFT%'
    from pg_constraint
    where conrelid = 'public.sales_order_creation_scopes'::regclass
      and contype = 'c'
      and pg_get_constraintdef(oid) like '%authority%'
    limit 1
  ), false),
  'scope authority check includes ADMIN_PARSER_DRAFT'
);

select * from finish();
rollback;