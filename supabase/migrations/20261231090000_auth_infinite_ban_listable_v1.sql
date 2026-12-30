-- Supabase Auth cannot read banned_until = 'infinity': one such row makes
-- GET /auth/v1/admin/users fail, which stops every staff invitation. Keep the
-- same accounts banned with a finite date. Idempotent.
UPDATE auth.users
SET banned_until = '2126-01-01 00:00:00+00'
WHERE banned_until = 'infinity';
