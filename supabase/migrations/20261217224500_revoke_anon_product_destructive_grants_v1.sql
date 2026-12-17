-- P0 least-privilege hardening: RLS does not protect TRUNCATE, so remove every
-- destructive table privilege granted directly to anon. Authenticated/staff RLS
-- and service_role privileges are intentionally unchanged.
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

REVOKE INSERT, UPDATE, DELETE, TRUNCATE
  ON TABLE public.products, public.product_bom
  FROM anon;
