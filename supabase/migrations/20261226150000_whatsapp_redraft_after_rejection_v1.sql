-- Let staff write a new order draft after the first one was rejected.
--
-- A potential order could hold one draft for ever, and a rejected draft still counted. The corrected draft was saved
-- but could not be linked, so it had no order evidence behind it and could not be sent for review. The rejected draft
-- keeps its link for the record. There can still be only one live draft per potential order.

begin;

drop index if exists public.sales_order_drafts_potential_order_unique;
create unique index sales_order_drafts_potential_order_unique
  on public.sales_order_drafts using btree (potential_order_id)
  where (potential_order_id is not null and status <> 'REJECTED');

create or replace function public.link_whatsapp_potential_order_draft(p_potential_order_id uuid, p_draft_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'auth', 'pg_temp'
AS $function$
begin
 if auth.uid() is null or not public.has_whatsapp_permission('wa.draft.manage') then raise exception 'WA3_DRAFT_MANAGE_REQUIRED' using errcode='P0001'; end if;
 -- Serialize all link attempts for a potential order, then lock the target draft.
 perform 1 from public.whatsapp_potential_orders where id=p_potential_order_id for update;
 if not found or not exists(select 1 from public.whatsapp_potential_orders where id=p_potential_order_id and disposition='ACTIVE_PENDING') then raise exception 'WA3_ACTIVE_POTENTIAL_ORDER_REQUIRED'; end if;
 perform 1 from public.sales_order_drafts where id=p_draft_id for update;
 if not found then raise exception 'WA3_DRAFT_NOT_FOUND'; end if;
 if exists(select 1 from public.sales_order_drafts where potential_order_id=p_potential_order_id and id<>p_draft_id and status<>'REJECTED') then raise exception 'WA3_DRAFT_LINK_CONFLICT' using errcode='P0001'; end if;
 if not exists(
  select 1 from public.sales_order_drafts d
  join public.whatsapp_messages wm on wm.packet_id=d.packet_id and wm.direction='inbound'
  join public.whatsapp_potential_orders po on po.id=p_potential_order_id
  where d.id=p_draft_id and wm.provider_message_id is not null
    and (wm.provider_message_id=po.provider_message_id or exists(
      select 1 from jsonb_array_elements(po.source_evidence) e where e->>'provider_message_id'=wm.provider_message_id
    ))
 ) then raise exception 'WA3_DRAFT_SOURCE_LINEAGE_MISMATCH' using errcode='P0001'; end if;
 update public.sales_order_drafts set potential_order_id=p_potential_order_id,updated_by=auth.uid(),updated_at=now() where id=p_draft_id and potential_order_id is null;
 if not found and not exists(select 1 from public.sales_order_drafts where id=p_draft_id and potential_order_id=p_potential_order_id) then raise exception 'WA3_DRAFT_LINK_CONFLICT'; end if;
end $function$;

revoke all on function public.link_whatsapp_potential_order_draft(uuid, uuid) from public, anon;
grant execute on function public.link_whatsapp_potential_order_draft(uuid, uuid) to authenticated, service_role;

commit;
