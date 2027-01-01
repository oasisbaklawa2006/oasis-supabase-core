-- The owner asked for the remaining test logins to be removed. Disable them
-- the way revoke_staff_user does: a finite ban, an inactive profile and no
-- live session. Nothing is deleted, so a ban can be lifted again. The list is
-- exact: a pattern could catch a sign-in another environment still uses.

CREATE FUNCTION public.disable_remaining_test_logins_v1()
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
  WHERE lower(email) IN (
    'ai-studio-smoketest-20260709b@oasisbaklawa.test',
    'arjun.mehta.b2b.test@example.com',
    'cat1-batch-1781041050714@oasis-import.local',
    'synthetic.buyer.cert@oasis-disposable.test',
    'w1c-confirm@example.com',
    'w1c-admin-smoke-06960e81@smoke.test',
    'w1c-fin-full-06960e81@smoke.test',
    'w1c-fin-smoke-29a10860@smoke.test',
    'w1c-fin6@smoke.test',
    'w1c-fin7@smoke.test',
    'w1c-finance-5529369e@smoke.test',
    'w1c-gate-5529369e@smoke.test',
    'w1c-gate4@smoke.test',
    'w1c-pack4@smoke.test',
    'w1c-packing-5529369e@smoke.test',
    'w1c-sales-smoke-29a10860@smoke.test',
    'w1c-sales5@smoke.test',
    'w1c-wa-admin-34c16f33@smoke.test',
    'w1c-wa-admin4@smoke.test'
  );

  UPDATE public.users SET is_active = false WHERE id = ANY (v_ids) AND is_active;
  UPDATE auth.users SET banned_until = statement_timestamp() + interval '100 years'
  WHERE id = ANY (v_ids) AND (banned_until IS NULL OR banned_until < statement_timestamp());
  DELETE FROM auth.sessions WHERE user_id = ANY (v_ids);
  DELETE FROM auth.refresh_tokens WHERE user_id = ANY (v_ids::text[]);

  RETURN coalesce(array_length(v_ids, 1), 0);
END;
$$;
REVOKE ALL ON FUNCTION public.disable_remaining_test_logins_v1() FROM PUBLIC, anon, authenticated, service_role;

SELECT public.disable_remaining_test_logins_v1();
