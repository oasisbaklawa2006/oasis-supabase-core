-- Contract for migration 20261223140000_c03_credit_favourites_42702_v1.sql.

begin;
select plan(4);

select ok(
  pg_get_functiondef('public.request_credit_authority_v1(uuid,uuid,uuid,uuid,text,numeric,text,text,text,text,text,timestamp with time zone,uuid)'::regprocedure)
    like '%order_payments op%'
    and pg_get_functiondef('public.request_credit_authority_v1(uuid,uuid,uuid,uuid,text,numeric,text,text,text,text,text,timestamp with time zone,uuid)'::regprocedure)
    like '%credit_requests cr%',
  'credit request RPC qualifies payment and prior-request status columns'
);

select ok(
  pg_get_functiondef('public.set_customer_product_favourite_v1(uuid,boolean)'::regprocedure)
    like '%customer_product_favourites AS cpf%',
  'favourite RPC qualifies conflict/delete product_id targets'
);

select ok(
  has_function_privilege('authenticated', 'public.request_credit_authority_v1(uuid,uuid,uuid,uuid,text,numeric,text,text,text,text,text,timestamp with time zone,uuid)', 'EXECUTE'),
  'credit request authenticated execute preserved'
);

select ok(
  has_function_privilege('authenticated', 'public.set_customer_product_favourite_v1(uuid,boolean)', 'EXECUTE'),
  'favourite authenticated execute preserved'
);

select * from finish();
rollback;