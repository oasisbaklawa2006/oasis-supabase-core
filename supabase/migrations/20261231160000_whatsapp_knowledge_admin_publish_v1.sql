-- Let an admin see the WhatsApp AI's product lists and switch an approved one on.
--
-- Submit, review and approve already exist for signed-in staff. Activation was callable only by the service role, and
-- nothing could read the list of submissions, so no list could go live without running SQL. This adds two functions:
-- a staff read of the recent lists (counts only, not their contents) and an ADMIN / SUPER_ADMIN activation that calls
-- the existing governed activation. Table access is unchanged.
--
-- The packet AI worker stops every job when the list is too large for it, so activation refuses more than 400
-- products. Release the worker that renders the compact list before using this.

begin;

create function public.is_whatsapp_knowledge_admin_v1()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(public.is_internal_staff(auth.uid()), false)
    and coalesce(upper(public.get_user_role(auth.uid())), '') in ('ADMIN', 'SUPER_ADMIN');
$$;
revoke all on function public.is_whatsapp_knowledge_admin_v1() from public, anon, authenticated, service_role;

create function public.whatsapp_list_intelligence_knowledge_v1()
returns table (
  id uuid, lifecycle text, product_count integer, alias_count integer, created_at timestamptz,
  created_by_me boolean, reviewed_at timestamptz, approved_at timestamptz, activated_at timestamptz, can_activate boolean
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not coalesce(public.is_internal_staff(auth.uid()), false) then
    raise exception 'KNOWLEDGE_FORBIDDEN' using errcode = '42501';
  end if;
  return query
    select s.id, s.lifecycle::text,
      (select count(*)::integer from pg_catalog.jsonb_object_keys(coalesce(s.knowledge -> 'sku_map', '{}'::jsonb))),
      (select count(*)::integer from pg_catalog.jsonb_object_keys(coalesce(s.knowledge -> 'aliases', '{}'::jsonb))),
      s.created_at, s.created_by = auth.uid(), s.reviewed_at, s.approved_at, s.activated_at,
      s.lifecycle::text = 'APPROVED' and public.is_whatsapp_knowledge_admin_v1()
    from public.whatsapp_intelligence_knowledge_snapshots s
    order by (s.lifecycle::text = 'ACTIVE') desc, s.created_at desc
    limit 10;
end;
$$;

create function public.whatsapp_admin_activate_intelligence_knowledge_v1(p_snapshot_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_whatsapp_knowledge_admin_v1() then
    raise exception 'KNOWLEDGE_FORBIDDEN' using errcode = '42501';
  end if;
  if (
    select count(*) from public.whatsapp_intelligence_knowledge_snapshots s,
      pg_catalog.jsonb_object_keys(coalesce(s.knowledge -> 'sku_map', '{}'::jsonb))
    where s.id = p_snapshot_id
  ) > 400 then
    raise exception 'KNOWLEDGE_TOO_LARGE_FOR_WORKER' using errcode = '22023';
  end if;
  perform public.whatsapp_activate_intelligence_knowledge_snapshot(p_snapshot_id);
end;
$$;

revoke all on function public.whatsapp_list_intelligence_knowledge_v1() from public, anon, authenticated, service_role;
revoke all on function public.whatsapp_admin_activate_intelligence_knowledge_v1(uuid)
  from public, anon, authenticated, service_role;
grant execute on function public.whatsapp_list_intelligence_knowledge_v1() to authenticated;
grant execute on function public.whatsapp_admin_activate_intelligence_knowledge_v1(uuid) to authenticated;

commit;
