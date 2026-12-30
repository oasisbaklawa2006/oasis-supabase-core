-- Contract for 20261231090000_auth_infinite_ban_listable_v1.
BEGIN;
SELECT plan(1);
SELECT is((SELECT count(*) FROM auth.users WHERE banned_until = 'infinity'), 0::bigint,
  'no account carries a ban date Supabase Auth cannot read');
SELECT * FROM finish();
ROLLBACK;
