-- Table privileges such as TRUNCATE bypass row-level security.
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

REVOKE ALL ON TABLE public.product_aliases FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.product_aliases TO authenticated;
DROP POLICY IF EXISTS "Authenticated can read product_aliases" ON public.product_aliases;
DROP POLICY IF EXISTS "Admins manage product_aliases" ON public.product_aliases;
CREATE POLICY "Staff can read product_aliases" ON public.product_aliases
  FOR SELECT TO authenticated USING (public.is_internal_staff(auth.uid()) IS TRUE);
