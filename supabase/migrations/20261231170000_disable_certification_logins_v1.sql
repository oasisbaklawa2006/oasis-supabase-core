-- The Step 1 certification run of August 2026 left its sign-ups enabled.
-- Disable them the way revoke_staff_user does: a finite ban (Supabase Auth
-- cannot read 'infinity'), an inactive profile and no live session. Nothing
-- about the account is deleted, so a ban can be lifted again.

CREATE FUNCTION public.disable_certification_logins_v1()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_ids uuid[];
BEGIN
  SELECT coalesce(array_agg(id), '{}') INTO v_ids
  FROM auth.users
  WHERE email ~ '^step1-cert-[^@]*@example\.invalid$';

  UPDATE public.users SET is_active = false WHERE id = ANY (v_ids) AND is_active;
  UPDATE auth.users SET banned_until = statement_timestamp() + interval '100 years'
  WHERE id = ANY (v_ids) AND (banned_until IS NULL OR banned_until < statement_timestamp());
  DELETE FROM auth.sessions WHERE user_id = ANY (v_ids);
  DELETE FROM auth.refresh_tokens WHERE user_id = ANY (v_ids::text[]);

  RETURN coalesce(array_length(v_ids, 1), 0);
END;
$$;
REVOKE ALL ON FUNCTION public.disable_certification_logins_v1() FROM PUBLIC, anon, authenticated, service_role;

SELECT public.disable_certification_logins_v1();
