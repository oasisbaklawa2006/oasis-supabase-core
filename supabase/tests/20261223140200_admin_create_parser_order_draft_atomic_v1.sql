-- Contract for migration 20261223140200_admin_create_parser_order_draft_atomic_v1.sql.

begin;
select plan(4);

select has_function(
  'public',
  'admin_create_parser_order_draft_atomic_v1',
  array[
    'uuid', 'text', 'text', 'text', 'text', 'numeric', 'numeric',
    'boolean', 'boolean', 'uuid', 'jsonb'
  ],
  'admin_create_parser_order_draft_atomic_v1 exists'
);

select ok(
  pg_get_functiondef('public.admin_create_parser_order_draft_atomic_v1(uuid,text,text,text,text,numeric,numeric,boolean,boolean,uuid,jsonb)'::regprocedure)
    like '%admin-parser-draft-wamid:%',
  'RPC serialises WAMID idempotency under advisory lock'
);

select ok(
  not has_function_privilege('authenticated', 'public.admin_create_parser_order_draft_atomic_v1(uuid,text,text,text,text,numeric,numeric,boolean,boolean,uuid,jsonb)', 'EXECUTE')
  and has_function_privilege('service_role', 'public.admin_create_parser_order_draft_atomic_v1(uuid,text,text,text,text,numeric,numeric,boolean,boolean,uuid,jsonb)', 'EXECUTE'),
  'admin draft atomic RPC is service_role only'
);

select ok(
  pg_get_functiondef('public.admin_create_parser_order_draft_atomic_v1(uuid,text,text,text,text,numeric,numeric,boolean,boolean,uuid,jsonb)'::regprocedure)
    like '%insert into public.order_items%',
  'RPC inserts order lines in the same transaction'
);

select * from finish();
rollback;