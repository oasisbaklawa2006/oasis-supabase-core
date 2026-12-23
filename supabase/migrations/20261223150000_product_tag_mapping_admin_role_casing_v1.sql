-- C-02 follow-up: product_tag_mapping was missed by the role-casing fix.
-- get_user_role() returns upper case, but this table's write policy compares it
-- with lower-case names, so every admin whose stored role is upper case has
-- product tag saves refused. Same predicate as product_tags in 20261223100000.

BEGIN;

DROP POLICY IF EXISTS "Admins manage product_tag_mapping" ON public.product_tag_mapping;
CREATE POLICY "Admins manage product_tag_mapping" ON public.product_tag_mapping
  FOR ALL TO authenticated
  USING (upper(public.get_user_role(auth.uid())) = ANY (ARRAY['ADMIN','SUPER_ADMIN']))
  WITH CHECK (upper(public.get_user_role(auth.uid())) = ANY (ARRAY['ADMIN','SUPER_ADMIN']));

-- Lower-case duplicate of the policy above. It also ignored is_active and
-- deleted_at, so a deactivated lower-case admin could still write tags.
DROP POLICY IF EXISTS "Admin full access to mapping" ON public.product_tag_mapping;

COMMIT;
