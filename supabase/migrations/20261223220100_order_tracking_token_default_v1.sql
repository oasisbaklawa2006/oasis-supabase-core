-- Orders saved without a tracking token failed: "function gen_random_bytes(integer) does not exist".
-- The trigger function's search_path is public only, and pgcrypto lives in extensions. The governed order functions
-- pass their own token, so only direct inserts were affected.
begin;
alter function public.generate_order_tracking_token() set search_path = pg_catalog, extensions;
commit;
