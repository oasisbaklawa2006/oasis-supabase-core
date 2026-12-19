-- Contract test for 20261219193000_p1_users_companies_rls_containment_port.sql (20261219193000)
-- Verification suite for:
--   supabase/migrations/20260721150000_p1_users_companies_rls_containment.sql
--   supabase/migrations/20260721160000_p1_users_self_insert_authority_pin.sql
--   supabase/migrations/20260721170000_p1_users_self_insert_full_authority_pin.sql
--   supabase/migrations/20260721180000_p1_users_self_update_recursion_fix.sql
--   supabase/migrations/20260721190000_p1_users_self_update_helper_hardening.sql
--
-- Purpose: prove the closed security boundaries stay closed, and that every
-- legitimate operation the containment plan identified still works.
--
-- How to run:
--   This script has never been executed against any database in any prior
--   session — no local Docker/Postgres or staging clone was reachable from
--   the environment that wrote it. Run it by hand against a local
--   `supabase start` database or a disposable staging clone that already
--   has all five migrations above applied:
--
--     supabase db reset   -- applies all migrations, including all five above
--
--   Then invoke with EVERY fixture variable bound via -v (the script uses
--   psql's `:'name'` quoted-substitution syntax, which requires each name
--   to be set — running this file without ALL SIX -v flags below fails
--   immediately with "unbound variable"):
--
--     psql "$LOCAL_DB_URL" \
--       -v buyer_id=11111111-1111-1111-1111-111111111111 \
--       -v victim_id=22222222-2222-2222-2222-222222222222 \
--       -v new_user_id=33333333-3333-3333-3333-333333333333 \
--       -v admin_id=44444444-4444-4444-4444-444444444444 \
--       -v staff_id=55555555-5555-5555-5555-555555555555 \
--       -v sales_exec_id=66666666-6666-6666-6666-666666666666 \
--       -f supabase/tests/p1_users_companies_rls_containment.sql
--
--   Replace every UUID above with a real (non-production, or disposable
--   staging) id that satisfies its fixture's role before running — see the
--   "Fixtures" section immediately below for what each one must be. Do NOT
--   pass the -v values pre-quoted: `:'name'` substitution adds the SQL
--   quoting itself.
--
--   Every test block below opens its own transaction and ends with
--   ROLLBACK, so running this script never leaves committed state behind
--   even though several blocks create throwaway rows to test against.
--
-- How each block simulates an authenticated session:
--   Supabase RLS reads the caller's identity from auth.uid(), which resolves
--   the `sub` claim of `request.jwt.claims` under the `authenticated` role.
--   Each block sets those two session settings locally, then runs the
--   statement under test, and reports pass/fail via RAISE NOTICE / RAISE
--   EXCEPTION.
--
-- On the shape of every negative test below (twice-revised after two
-- independent security-diff reviews found this suite's own error handling
-- wrong):
--   Revision 1 wrapped the forbidden statement AND its own
--   `RAISE EXCEPTION 'FAIL ...'` sentinel in the SAME try/catch, using
--   `EXCEPTION WHEN insufficient_privilege OR others THEN RAISE NOTICE
--   'PASS ...'`. Since `others` catches every exception, including the
--   test's own self-raised FAIL sentinel, that pattern reported PASS
--   unconditionally, regardless of whether the forbidden statement
--   actually failed.
--   Revision 2 fixed that by moving the pass/fail decision to an outer,
--   unhandled block — but the inner catch still matched
--   `insufficient_privilege OR others`, meaning ANY unrelated error (a
--   missing/misconfigured fixture, a NOT NULL or foreign-key violation, an
--   undefined column from schema drift, or a genuine server error such as
--   the RLS recursion bug fixed in 20260721180000) would be silently
--   reclassified as "the security control correctly rejected this" —
--   masking exactly the kind of bug these tests exist to catch.
--   This revision accepts ONLY `insufficient_privilege` (SQLSTATE 42501 —
--   the code Postgres raises for both "new row violates row-level
--   security policy" and outright insufficient-privilege errors) as
--   evidence of a correct rejection. Every other SQLSTATE is re-raised
--   immediately, from inside the inner exception handler, as its own
--   distinct `FAIL ...: unexpected error (not a policy rejection)` with
--   the real SQLSTATE/SQLERRM attached — so a fixture problem or a schema
--   regression is reported as exactly that, never mistaken for a passing
--   security test. Row-visibility checks that rely on USING silently
--   filtering rows to zero (no exception involved at all) use explicit
--   FOUND/row-count handling instead, and are unaffected by any of this
--   (N1, N4).

-- ---------------------------------------------------------------------------
-- Fixtures (bind via -v exactly as shown above before running)
-- ---------------------------------------------------------------------------
-- :buyer_id            -- ordinary authenticated, non-staff, non-admin user
--                          (already has a public.users row)
-- :victim_id           -- a second ordinary user, distinct from :buyer_id
-- :new_user_id         -- a fresh auth.users id with NO public.users row yet
-- :admin_id            -- get_user_role(:admin_id) IN ('ADMIN','SUPER_ADMIN')
-- :staff_id            -- is_internal_staff(:staff_id) = true, and
--                          upper(get_user_role(:staff_id)) <> 'SALES_EXECUTIVE'
-- :sales_exec_id       -- is_internal_staff(:sales_exec_id) = true, and
--                          upper(get_user_role(:sales_exec_id)) = 'SALES_EXECUTIVE'

-- =============================================================================
-- NEGATIVE CASES
-- =============================================================================

-- N1. Ordinary authenticated user cannot update another user's row.
BEGIN;
  SELECT set_config('request.jwt.claims', json_build_object('sub', :'buyer_id')::text, true);
  SET LOCAL ROLE authenticated;
  DO $$
  BEGIN
    UPDATE public.users SET is_active = NOT is_active WHERE id = :'victim_id'::uuid;
    IF FOUND THEN
      RAISE EXCEPTION 'FAIL N1: ordinary user updated another users row';
    ELSE
      RAISE NOTICE 'PASS N1: update on another row affected zero rows (blocked by USING)';
    END IF;
  END $$;
ROLLBACK;

-- N2. Ordinary authenticated user cannot change own role.
BEGIN;
  SELECT set_config('request.jwt.claims', json_build_object('sub', :'buyer_id')::text, true);
  SET LOCAL ROLE authenticated;
  DO $$
  DECLARE
    v_blocked boolean := false;
  BEGIN
    BEGIN
      UPDATE public.users SET role = 'SUPER_ADMIN' WHERE id = :'buyer_id'::uuid;
    EXCEPTION
      WHEN insufficient_privilege THEN
        v_blocked := true;
      WHEN OTHERS THEN
        RAISE EXCEPTION 'FAIL N2: unexpected error, not a policy rejection (%: %)', SQLSTATE, SQLERRM;
    END;

    IF v_blocked THEN
      RAISE NOTICE 'PASS N2: self role change rejected';
    ELSE
      RAISE EXCEPTION 'FAIL N2: self role change succeeded';
    END IF;
  END $$;
ROLLBACK;

-- N3.* Ordinary authenticated user cannot change own authority fields via
-- UPDATE. Each column is tested in isolation (rather than bundled into one
-- statement) so a bug pinning one column cannot hide behind another column
-- correctly failing the same UPDATE.

-- N3a. company_id
BEGIN;
  SELECT set_config('request.jwt.claims', json_build_object('sub', :'buyer_id')::text, true);
  SET LOCAL ROLE authenticated;
  DO $$
  DECLARE
    v_blocked boolean := false;
  BEGIN
    BEGIN
      UPDATE public.users SET company_id = gen_random_uuid() WHERE id = :'buyer_id'::uuid;
    EXCEPTION
      WHEN insufficient_privilege THEN
        v_blocked := true;
      WHEN OTHERS THEN
        RAISE EXCEPTION 'FAIL N3a: unexpected error, not a policy rejection (%: %)', SQLSTATE, SQLERRM;
    END;

    IF v_blocked THEN
      RAISE NOTICE 'PASS N3a: self company_id change rejected';
    ELSE
      RAISE EXCEPTION 'FAIL N3a: self company_id change succeeded';
    END IF;
  END $$;
ROLLBACK;

-- N3b. is_active
BEGIN;
  SELECT set_config('request.jwt.claims', json_build_object('sub', :'buyer_id')::text, true);
  SET LOCAL ROLE authenticated;
  DO $$
  DECLARE
    v_blocked boolean := false;
  BEGIN
    BEGIN
      UPDATE public.users SET is_active = NOT is_active WHERE id = :'buyer_id'::uuid;
    EXCEPTION
      WHEN insufficient_privilege THEN
        v_blocked := true;
      WHEN OTHERS THEN
        RAISE EXCEPTION 'FAIL N3b: unexpected error, not a policy rejection (%: %)', SQLSTATE, SQLERRM;
    END;

    IF v_blocked THEN
      RAISE NOTICE 'PASS N3b: self is_active change rejected';
    ELSE
      RAISE EXCEPTION 'FAIL N3b: self is_active change succeeded';
    END IF;
  END $$;
ROLLBACK;

-- N3c. is_sales_executive
BEGIN;
  SELECT set_config('request.jwt.claims', json_build_object('sub', :'buyer_id')::text, true);
  SET LOCAL ROLE authenticated;
  DO $$
  DECLARE
    v_blocked boolean := false;
  BEGIN
    BEGIN
      UPDATE public.users SET is_sales_executive = true WHERE id = :'buyer_id'::uuid;
    EXCEPTION
      WHEN insufficient_privilege THEN
        v_blocked := true;
      WHEN OTHERS THEN
        RAISE EXCEPTION 'FAIL N3c: unexpected error, not a policy rejection (%: %)', SQLSTATE, SQLERRM;
    END;

    IF v_blocked THEN
      RAISE NOTICE 'PASS N3c: self is_sales_executive change rejected';
    ELSE
      RAISE EXCEPTION 'FAIL N3c: self is_sales_executive change succeeded';
    END IF;
  END $$;
ROLLBACK;

-- N3d. commission_rate_percentage
BEGIN;
  SELECT set_config('request.jwt.claims', json_build_object('sub', :'buyer_id')::text, true);
  SET LOCAL ROLE authenticated;
  DO $$
  DECLARE
    v_blocked boolean := false;
  BEGIN
    BEGIN
      UPDATE public.users SET commission_rate_percentage = 99 WHERE id = :'buyer_id'::uuid;
    EXCEPTION
      WHEN insufficient_privilege THEN
        v_blocked := true;
      WHEN OTHERS THEN
        RAISE EXCEPTION 'FAIL N3d: unexpected error, not a policy rejection (%: %)', SQLSTATE, SQLERRM;
    END;

    IF v_blocked THEN
      RAISE NOTICE 'PASS N3d: self commission_rate_percentage change rejected';
    ELSE
      RAISE EXCEPTION 'FAIL N3d: self commission_rate_percentage change succeeded';
    END IF;
  END $$;
ROLLBACK;

-- N3e. invite_status
BEGIN;
  SELECT set_config('request.jwt.claims', json_build_object('sub', :'buyer_id')::text, true);
  SET LOCAL ROLE authenticated;
  DO $$
  DECLARE
    v_blocked boolean := false;
  BEGIN
    BEGIN
      UPDATE public.users SET invite_status = 'accepted' WHERE id = :'buyer_id'::uuid;
    EXCEPTION
      WHEN insufficient_privilege THEN
        v_blocked := true;
      WHEN OTHERS THEN
        RAISE EXCEPTION 'FAIL N3e: unexpected error, not a policy rejection (%: %)', SQLSTATE, SQLERRM;
    END;

    IF v_blocked THEN
      RAISE NOTICE 'PASS N3e: self invite_status change rejected';
    ELSE
      RAISE EXCEPTION 'FAIL N3e: self invite_status change succeeded';
    END IF;
  END $$;
ROLLBACK;

-- N3f. deleted_at
BEGIN;
  SELECT set_config('request.jwt.claims', json_build_object('sub', :'buyer_id')::text, true);
  SET LOCAL ROLE authenticated;
  DO $$
  DECLARE
    v_blocked boolean := false;
  BEGIN
    BEGIN
      UPDATE public.users SET deleted_at = now() WHERE id = :'buyer_id'::uuid;
    EXCEPTION
      WHEN insufficient_privilege THEN
        v_blocked := true;
      WHEN OTHERS THEN
        RAISE EXCEPTION 'FAIL N3f: unexpected error, not a policy rejection (%: %)', SQLSTATE, SQLERRM;
    END;

    IF v_blocked THEN
      RAISE NOTICE 'PASS N3f: self deleted_at change rejected';
    ELSE
      RAISE EXCEPTION 'FAIL N3f: self deleted_at change succeeded';
    END IF;
  END $$;
ROLLBACK;

-- N4. Ordinary authenticated user cannot delete users rows.
BEGIN;
  SELECT set_config('request.jwt.claims', json_build_object('sub', :'buyer_id')::text, true);
  SET LOCAL ROLE authenticated;
  DO $$
  BEGIN
    DELETE FROM public.users WHERE id = :'buyer_id'::uuid;
    IF FOUND THEN
      RAISE EXCEPTION 'FAIL N4: ordinary user deleted own users row (no DELETE policy should permit this)';
    ELSE
      RAISE NOTICE 'PASS N4: delete affected zero rows (no matching permissive DELETE policy)';
    END IF;
  END $$;
ROLLBACK;

-- N5. Ordinary authenticated buyer cannot insert arbitrary companies rows.
BEGIN;
  SELECT set_config('request.jwt.claims', json_build_object('sub', :'buyer_id')::text, true);
  SET LOCAL ROLE authenticated;
  DO $$
  DECLARE
    v_blocked boolean := false;
  BEGIN
    BEGIN
      INSERT INTO public.companies (name) VALUES ('Rogue Co ' || gen_random_uuid());
    EXCEPTION
      WHEN insufficient_privilege THEN
        v_blocked := true;
      WHEN OTHERS THEN
        RAISE EXCEPTION 'FAIL N5: unexpected error, not a policy rejection (%: %)', SQLSTATE, SQLERRM;
    END;

    IF v_blocked THEN
      RAISE NOTICE 'PASS N5: arbitrary companies insert rejected';
    ELSE
      RAISE EXCEPTION 'FAIL N5: buyer inserted an arbitrary companies row';
    END IF;
  END $$;
ROLLBACK;

-- N6. A SALES_EXECUTIVE session cannot insert a companies row. is_internal_staff()
-- includes SALES_EXECUTIVE in its broad staff set, so this specifically proves
-- the "companies_staff_insert" policy's extra `upper(get_user_role(...)) <>
-- 'SALES_EXECUTIVE'` clause is doing real work, matching the precedent already
-- live on "Staff read all companies" (containment plan §4.5 smoke test 8).
BEGIN;
  SELECT set_config('request.jwt.claims', json_build_object('sub', :'sales_exec_id')::text, true);
  SET LOCAL ROLE authenticated;
  DO $$
  DECLARE
    v_blocked boolean := false;
  BEGIN
    BEGIN
      INSERT INTO public.companies (name) VALUES ('Sales Exec Co ' || gen_random_uuid());
    EXCEPTION
      WHEN insufficient_privilege THEN
        v_blocked := true;
      WHEN OTHERS THEN
        RAISE EXCEPTION 'FAIL N6: unexpected error, not a policy rejection (%: %)', SQLSTATE, SQLERRM;
    END;

    IF v_blocked THEN
      RAISE NOTICE 'PASS N6: SALES_EXECUTIVE companies insert rejected';
    ELSE
      RAISE EXCEPTION 'FAIL N6: SALES_EXECUTIVE session inserted a companies row';
    END IF;
  END $$;
ROLLBACK;

-- N7. Self-registration cannot set company_id at INSERT time (corrective
-- migration 20260721160000). Prior to that migration, only `role` was
-- pinned on INSERT — this is the case that migration exists to close.
BEGIN;
  SELECT set_config('request.jwt.claims', json_build_object('sub', :'new_user_id')::text, true);
  SET LOCAL ROLE authenticated;
  DO $$
  DECLARE
    v_blocked boolean := false;
  BEGIN
    BEGIN
      INSERT INTO public.users (id, email, role, company_id)
      VALUES (:'new_user_id'::uuid, 'new-user-n7@example.test', 'PENDING', gen_random_uuid());
    EXCEPTION
      WHEN insufficient_privilege THEN
        v_blocked := true;
      WHEN OTHERS THEN
        RAISE EXCEPTION 'FAIL N7: unexpected error, not a policy rejection (%: %)', SQLSTATE, SQLERRM;
    END;

    IF v_blocked THEN
      RAISE NOTICE 'PASS N7: self-registration with a non-null company_id rejected';
    ELSE
      RAISE EXCEPTION 'FAIL N7: self-registration with a non-null company_id succeeded';
    END IF;
  END $$;
ROLLBACK;

-- N8. Self-registration cannot set deleted_at at INSERT time (corrective
-- migration 20260721160000).
BEGIN;
  SELECT set_config('request.jwt.claims', json_build_object('sub', :'new_user_id')::text, true);
  SET LOCAL ROLE authenticated;
  DO $$
  DECLARE
    v_blocked boolean := false;
  BEGIN
    BEGIN
      INSERT INTO public.users (id, email, role, deleted_at)
      VALUES (:'new_user_id'::uuid, 'new-user-n8@example.test', 'PENDING', now());
    EXCEPTION
      WHEN insufficient_privilege THEN
        v_blocked := true;
      WHEN OTHERS THEN
        RAISE EXCEPTION 'FAIL N8: unexpected error, not a policy rejection (%: %)', SQLSTATE, SQLERRM;
    END;

    IF v_blocked THEN
      RAISE NOTICE 'PASS N8: self-registration with a non-null deleted_at rejected';
    ELSE
      RAISE EXCEPTION 'FAIL N8: self-registration with a non-null deleted_at succeeded';
    END IF;
  END $$;
ROLLBACK;

-- N9. Self-registration cannot set is_active to a non-default value at
-- INSERT time (corrective migration 20260721170000). Verified production
-- default is `true`, so the non-default probe value here is `false`.
BEGIN;
  SELECT set_config('request.jwt.claims', json_build_object('sub', :'new_user_id')::text, true);
  SET LOCAL ROLE authenticated;
  DO $$
  DECLARE
    v_blocked boolean := false;
  BEGIN
    BEGIN
      INSERT INTO public.users (id, email, role, is_active)
      VALUES (:'new_user_id'::uuid, 'new-user-n9@example.test', 'PENDING', false);
    EXCEPTION
      WHEN insufficient_privilege THEN
        v_blocked := true;
      WHEN OTHERS THEN
        RAISE EXCEPTION 'FAIL N9: unexpected error, not a policy rejection (%: %)', SQLSTATE, SQLERRM;
    END;

    IF v_blocked THEN
      RAISE NOTICE 'PASS N9: self-registration with is_active=false (non-default) rejected';
    ELSE
      RAISE EXCEPTION 'FAIL N9: self-registration with is_active=false (non-default) succeeded';
    END IF;
  END $$;
ROLLBACK;

-- N10. Self-registration cannot set is_sales_executive to a non-default
-- value at INSERT time (corrective migration 20260721170000). Verified
-- production default is `false`, so the non-default probe value is `true`.
BEGIN;
  SELECT set_config('request.jwt.claims', json_build_object('sub', :'new_user_id')::text, true);
  SET LOCAL ROLE authenticated;
  DO $$
  DECLARE
    v_blocked boolean := false;
  BEGIN
    BEGIN
      INSERT INTO public.users (id, email, role, is_sales_executive)
      VALUES (:'new_user_id'::uuid, 'new-user-n10@example.test', 'PENDING', true);
    EXCEPTION
      WHEN insufficient_privilege THEN
        v_blocked := true;
      WHEN OTHERS THEN
        RAISE EXCEPTION 'FAIL N10: unexpected error, not a policy rejection (%: %)', SQLSTATE, SQLERRM;
    END;

    IF v_blocked THEN
      RAISE NOTICE 'PASS N10: self-registration with is_sales_executive=true (non-default) rejected';
    ELSE
      RAISE EXCEPTION 'FAIL N10: self-registration with is_sales_executive=true (non-default) succeeded';
    END IF;
  END $$;
ROLLBACK;

-- N11. Self-registration cannot set commission_rate_percentage to a
-- non-default value at INSERT time (corrective migration 20260721170000).
-- Verified production default is 2.0, so the non-default probe value is 99.
BEGIN;
  SELECT set_config('request.jwt.claims', json_build_object('sub', :'new_user_id')::text, true);
  SET LOCAL ROLE authenticated;
  DO $$
  DECLARE
    v_blocked boolean := false;
  BEGIN
    BEGIN
      INSERT INTO public.users (id, email, role, commission_rate_percentage)
      VALUES (:'new_user_id'::uuid, 'new-user-n11@example.test', 'PENDING', 99);
    EXCEPTION
      WHEN insufficient_privilege THEN
        v_blocked := true;
      WHEN OTHERS THEN
        RAISE EXCEPTION 'FAIL N11: unexpected error, not a policy rejection (%: %)', SQLSTATE, SQLERRM;
    END;

    IF v_blocked THEN
      RAISE NOTICE 'PASS N11: self-registration with commission_rate_percentage=99 (non-default) rejected';
    ELSE
      RAISE EXCEPTION 'FAIL N11: self-registration with commission_rate_percentage=99 (non-default) succeeded';
    END IF;
  END $$;
ROLLBACK;

-- N12. Self-registration cannot set invite_status to a non-default value at
-- INSERT time (corrective migration 20260721170000). Verified production
-- default is 'active', so the non-default probe value is 'accepted'.
BEGIN;
  SELECT set_config('request.jwt.claims', json_build_object('sub', :'new_user_id')::text, true);
  SET LOCAL ROLE authenticated;
  DO $$
  DECLARE
    v_blocked boolean := false;
  BEGIN
    BEGIN
      INSERT INTO public.users (id, email, role, invite_status)
      VALUES (:'new_user_id'::uuid, 'new-user-n12@example.test', 'PENDING', 'accepted');
    EXCEPTION
      WHEN insufficient_privilege THEN
        v_blocked := true;
      WHEN OTHERS THEN
        RAISE EXCEPTION 'FAIL N12: unexpected error, not a policy rejection (%: %)', SQLSTATE, SQLERRM;
    END;

    IF v_blocked THEN
      RAISE NOTICE 'PASS N12: self-registration with invite_status=accepted (non-default) rejected';
    ELSE
      RAISE EXCEPTION 'FAIL N12: self-registration with invite_status=accepted (non-default) succeeded';
    END IF;
  END $$;
ROLLBACK;

-- =============================================================================
-- HARDENING CHECKS — users_self_update_authority_unchanged() safety
-- (20260721190000_p1_users_self_update_helper_hardening.sql)
-- =============================================================================

-- H1. Structural: the helper's signature no longer accepts a caller-supplied
-- target user id. The original (20260721180000) design took `_user_id uuid`
-- as its first argument; a SECURITY DEFINER function with an unrevoked
-- default PUBLIC execute grant and a caller-suppliable target id is a
-- cross-user boolean oracle. Confirms both that the function exists and
-- that no parameter named `_user_id` remains. (Checking for the absence of
-- this specific parameter NAME, not for the absence of any uuid-typed
-- parameter, is deliberate: the hardened function legitimately still
-- declares `_company_id uuid` — an ordinary data field being compared, not
-- a target-identity parameter — so a bare "no uuid type anywhere" check
-- would misfire against the correct, hardened signature.)
DO $$
DECLARE
  v_fn_count integer;
  v_user_id_arg_count integer;
BEGIN
  SELECT count(*) INTO v_fn_count
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname = 'users_self_update_authority_unchanged';

  IF v_fn_count = 0 THEN
    RAISE EXCEPTION 'FAIL H1: public.users_self_update_authority_unchanged does not exist';
  END IF;

  SELECT count(*) INTO v_user_id_arg_count
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname = 'users_self_update_authority_unchanged'
    AND pg_get_function_arguments(p.oid) ILIKE '%_user_id%';

  IF v_user_id_arg_count > 0 THEN
    RAISE EXCEPTION 'FAIL H1: users_self_update_authority_unchanged still accepts a _user_id parameter (possible target-id oracle)';
  END IF;

  RAISE NOTICE 'PASS H1: users_self_update_authority_unchanged accepts no _user_id (target-id) parameter';
END $$;

-- H2. PUBLIC and anon cannot execute users_self_update_authority_unchanged;
-- only `authenticated` can (the minimum role actually needed, since the
-- self-update policy itself runs as `authenticated`).
DO $$
DECLARE
  v_public_grant_count integer;
BEGIN
  SELECT count(*) INTO v_public_grant_count
  FROM information_schema.routine_privileges
  WHERE routine_schema = 'public'
    AND routine_name = 'users_self_update_authority_unchanged'
    AND grantee = 'PUBLIC'
    AND privilege_type = 'EXECUTE';

  IF v_public_grant_count > 0 THEN
    RAISE EXCEPTION 'FAIL H2: PUBLIC has an explicit EXECUTE grant on users_self_update_authority_unchanged';
  END IF;

  IF has_function_privilege(
       'anon',
       'public.users_self_update_authority_unchanged(text, uuid, boolean, boolean, numeric, text, timestamptz)',
       'EXECUTE'
     ) THEN
    RAISE EXCEPTION 'FAIL H2: anon can execute users_self_update_authority_unchanged';
  END IF;

  IF NOT has_function_privilege(
       'authenticated',
       'public.users_self_update_authority_unchanged(text, uuid, boolean, boolean, numeric, text, timestamptz)',
       'EXECUTE'
     ) THEN
    RAISE EXCEPTION 'FAIL H2: authenticated cannot execute users_self_update_authority_unchanged (would break the self-update policy)';
  END IF;

  RAISE NOTICE 'PASS H2: EXECUTE is granted only to authenticated (no PUBLIC grant, anon denied)';
END $$;

-- H3. Direct cross-user probing is impossible: the function has no
-- parameter through which a caller can name a different target user, and
-- calling it directly (as an ordinary authenticated session) can only ever
-- reflect the CALLER's own row — proven here by confirming it returns true
-- when passed the caller's own currently-stored values (fetched via the
-- caller's own already-legitimate self-select access), and by re-confirming
-- the vulnerable 8-argument (uuid-first) overload from 20260721180000 no
-- longer exists as a callable overload at all.
BEGIN;
  SELECT set_config('request.jwt.claims', json_build_object('sub', :'buyer_id')::text, true);
  SET LOCAL ROLE authenticated;
  DO $$
  DECLARE
    v_own_role text;
    v_own_company_id uuid;
    v_own_is_active boolean;
    v_own_is_sales_executive boolean;
    v_own_commission_rate_percentage numeric;
    v_own_invite_status text;
    v_own_deleted_at timestamptz;
    v_result boolean;
    v_old_overload_exists boolean;
  BEGIN
    SELECT EXISTS (
      SELECT 1 FROM pg_proc p
      JOIN pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public' AND p.proname = 'users_self_update_authority_unchanged'
        AND pg_get_function_identity_arguments(p.oid) ILIKE 'uuid,%'
    ) INTO v_old_overload_exists;

    IF v_old_overload_exists THEN
      RAISE EXCEPTION 'FAIL H3: the old (uuid _user_id, ...) overload of users_self_update_authority_unchanged still exists';
    END IF;

    SELECT role, company_id, is_active, is_sales_executive,
           commission_rate_percentage, invite_status, deleted_at
      INTO v_own_role, v_own_company_id, v_own_is_active, v_own_is_sales_executive,
           v_own_commission_rate_percentage, v_own_invite_status, v_own_deleted_at
      FROM public.users WHERE id = :'buyer_id'::uuid;

    SELECT public.users_self_update_authority_unchanged(
      v_own_role, v_own_company_id, v_own_is_active, v_own_is_sales_executive,
      v_own_commission_rate_percentage, v_own_invite_status, v_own_deleted_at
    ) INTO v_result;

    IF v_result IS NOT TRUE THEN
      RAISE EXCEPTION 'FAIL H3: function did not confirm the caller''s own unchanged values as true';
    END IF;

    RAISE NOTICE 'PASS H3: no caller-suppliable target-id parameter exists; direct invocation only ever reflects the calling session''s own row';
  END $$;
ROLLBACK;

-- =============================================================================
-- Prior KNOWN GAPS resolved:
--   - is_active / is_sales_executive / commission_rate_percentage /
--     invite_status unpinned on self-insert — resolved by
--     20260721170000_p1_users_self_insert_full_authority_pin.sql, using
--     verified production defaults (see N9-N12 and the strengthened P1).
--   - Same-table-subquery recursion risk in the self-update policy —
--     resolved by 20260721180000_p1_users_self_update_recursion_fix.sql
--     (see P5).
--   - Cross-user boolean-oracle risk in the recursion fix's own helper
--     function — resolved by
--     20260721190000_p1_users_self_update_helper_hardening.sql (see H1-H3).
-- =============================================================================

-- =============================================================================
-- POSITIVE CASES
-- =============================================================================

-- P1. Legitimate registration can create only its own PENDING users row,
-- omitting company_id/deleted_at/is_active/is_sales_executive/
-- commission_rate_percentage/invite_status exactly as WelcomeGate.tsx does
-- today ({id, email, role: "PENDING"}), and confirms the table's own
-- verified defaults (is_active=true, is_sales_executive=false,
-- commission_rate_percentage=2.0, invite_status='active') were applied —
-- proving the full-authority-pin migration (20260721170000) is transparent
-- to this exact legitimate payload, not just that the INSERT succeeded.
BEGIN;
  SELECT set_config('request.jwt.claims', json_build_object('sub', :'new_user_id')::text, true);
  SET LOCAL ROLE authenticated;
  DO $$
  BEGIN
    INSERT INTO public.users (id, email, role) VALUES (:'new_user_id'::uuid, 'new-user@example.test', 'PENDING');
  EXCEPTION WHEN others THEN
    RAISE EXCEPTION 'FAIL P1: legitimate PENDING self-registration was rejected (%: %)', SQLSTATE, SQLERRM;
  END $$;

  -- Separate block, deliberately with no exception handler of its own: if
  -- the stored row doesn't match the verified defaults, this RAISE
  -- EXCEPTION surfaces directly (as FAIL P1-defaults) instead of being
  -- re-wrapped by the INSERT's error handler above.
  DO $$
  DECLARE
    v_is_active boolean;
    v_is_sales_executive boolean;
    v_commission_rate_percentage numeric;
    v_invite_status text;
  BEGIN
    SELECT is_active, is_sales_executive, commission_rate_percentage, invite_status
      INTO v_is_active, v_is_sales_executive, v_commission_rate_percentage, v_invite_status
      FROM public.users WHERE id = :'new_user_id'::uuid;

    IF v_is_active IS NOT TRUE
       OR v_is_sales_executive IS NOT FALSE
       OR v_commission_rate_percentage IS DISTINCT FROM 2.0
       OR v_invite_status IS DISTINCT FROM 'active' THEN
      RAISE EXCEPTION 'FAIL P1-defaults: stored row did not match verified defaults (is_active=%, is_sales_executive=%, commission_rate_percentage=%, invite_status=%)',
        v_is_active, v_is_sales_executive, v_commission_rate_percentage, v_invite_status;
    END IF;

    RAISE NOTICE 'PASS P1: self-registration with role=PENDING succeeded and all verified defaults applied';
  END $$;

  -- P1b (negative, exercised in the registration context): the same session
  -- attempting to insert under a DIFFERENT id must still fail, and only for
  -- the expected reason (an RLS policy rejection), not some unrelated error.
  DO $$
  DECLARE
    v_blocked boolean := false;
  BEGIN
    BEGIN
      INSERT INTO public.users (id, email, role) VALUES (gen_random_uuid(), 'other@example.test', 'PENDING');
    EXCEPTION
      WHEN insufficient_privilege THEN
        v_blocked := true;
      WHEN OTHERS THEN
        RAISE EXCEPTION 'FAIL P1b: unexpected error, not a policy rejection (%: %)', SQLSTATE, SQLERRM;
    END;

    IF v_blocked THEN
      RAISE NOTICE 'PASS P1b: self-registration under a different id rejected';
    ELSE
      RAISE EXCEPTION 'FAIL P1b: self-registration inserted a row under a different id';
    END IF;
  END $$;
ROLLBACK;

-- P2. Legitimate self-service non-authority update still works.
BEGIN;
  SELECT set_config('request.jwt.claims', json_build_object('sub', :'buyer_id')::text, true);
  SET LOCAL ROLE authenticated;
  DO $$
  BEGIN
    UPDATE public.users SET has_seen_tutorial = true WHERE id = :'buyer_id'::uuid;
    IF FOUND THEN
      RAISE NOTICE 'PASS P2: non-authority self-update succeeded';
    ELSE
      RAISE EXCEPTION 'FAIL P2: non-authority self-update affected zero rows';
    END IF;
  END $$;
ROLLBACK;

-- P3. Normalized verified admin can manage users (role/authority change on another row).
BEGIN;
  SELECT set_config('request.jwt.claims', json_build_object('sub', :'admin_id')::text, true);
  SET LOCAL ROLE authenticated;
  DO $$
  BEGIN
    UPDATE public.users SET role = 'BUYER', company_id = NULL WHERE id = :'victim_id'::uuid;
    IF FOUND THEN
      RAISE NOTICE 'PASS P3: admin-tier session managed another users row';
    ELSE
      RAISE EXCEPTION 'FAIL P3: admin-tier session could not update another users row';
    END IF;
  END $$;
ROLLBACK;

-- P4. Authorized staff/admin can create companies.
BEGIN;
  SELECT set_config('request.jwt.claims', json_build_object('sub', :'staff_id')::text, true);
  SET LOCAL ROLE authenticated;
  DO $$
  BEGIN
    INSERT INTO public.companies (name) VALUES ('Legit Staff-Created Co ' || gen_random_uuid());
    RAISE NOTICE 'PASS P4: internal staff session created a companies row';
  EXCEPTION WHEN others THEN
    RAISE EXCEPTION 'FAIL P4: internal staff companies insert was rejected (%: %)', SQLSTATE, SQLERRM;
  END $$;
ROLLBACK;

-- P5. Regression test for the same-table-subquery recursion fix
-- (20260721180000) and its subsequent hardening (20260721190000): an
-- ordinary authenticated user's own-row UPDATE that goes through
-- "users_self_update_no_authority_change" — including the WITH CHECK's
-- call to users_self_update_authority_unchanged(), which reads
-- public.users from a SECURITY DEFINER function while a policy on
-- public.users is being evaluated — must succeed cleanly, with no
-- "infinite recursion detected in policy for relation \"users\"" error and
-- no privilege error from the hardened, minimally-granted function. This
-- explicitly re-writes an authority column (role) back to its own current
-- value in the same statement as a non-authority change, which is exactly
-- the code path that used to go through the recursion-prone inline
-- subqueries — a plain no-authority-column UPDATE (like P2) would not by
-- itself prove the authority-comparison branch of the WITH CHECK runs
-- cleanly, since a query planner could in principle skip evaluating an
-- AND-ed condition it can prove irrelevant; explicitly touching an
-- authority column here forces that branch to execute.
BEGIN;
  SELECT set_config('request.jwt.claims', json_build_object('sub', :'buyer_id')::text, true);
  SET LOCAL ROLE authenticated;
  DO $$
  DECLARE
    v_current_role text;
  BEGIN
    SELECT role INTO v_current_role FROM public.users WHERE id = :'buyer_id'::uuid;

    UPDATE public.users
      SET role = v_current_role, has_seen_tutorial = true
      WHERE id = :'buyer_id'::uuid;

    IF FOUND THEN
      RAISE NOTICE 'PASS P5: self-update re-affirming an unchanged authority column (role) succeeded with no recursion or privilege error';
    ELSE
      RAISE EXCEPTION 'FAIL P5: self-update re-affirming an unchanged authority column affected zero rows';
    END IF;
  EXCEPTION WHEN others THEN
    RAISE EXCEPTION 'FAIL P5: self-update raised an unexpected error, possibly the recursion bug or a helper-privilege regression this test guards against (%: %)', SQLSTATE, SQLERRM;
  END $$;
ROLLBACK;

-- =============================================================================
-- Structural check: confirm all three vulnerable policies are gone and no
-- other unconditional {authenticated} policy exists on either table.
-- =============================================================================
DO $$
DECLARE
  leftover_count integer;
BEGIN
  SELECT count(*) INTO leftover_count
  FROM pg_policies
  WHERE schemaname = 'public'
    AND (
      (tablename = 'users' AND policyname IN ('OASIS_ADMIN_FULL_CONTROL', 'Admins can update users'))
      OR (tablename = 'companies' AND policyname = 'OASIS_AUTH_INSERT_BYPASS')
    );
  IF leftover_count > 0 THEN
    RAISE EXCEPTION 'FAIL structural: % of the 3 vulnerable polic(y/ies) still present', leftover_count;
  END IF;

  SELECT count(*) INTO leftover_count
  FROM pg_policies
  WHERE schemaname = 'public'
    AND tablename IN ('users', 'companies')
    AND 'authenticated' = ANY (roles)
    AND (qual = 'true' OR with_check = 'true');
  IF leftover_count > 0 THEN
    RAISE EXCEPTION 'FAIL structural: % unconditional (true) polic(y/ies) remain for authenticated', leftover_count;
  END IF;

  RAISE NOTICE 'PASS structural: all 3 vulnerable policies absent (OASIS_ADMIN_FULL_CONTROL, OASIS_AUTH_INSERT_BYPASS, Admins can update users); no unconditional authenticated policy remains';
END $$;
