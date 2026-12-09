create table if not exists public.product_alias_write_audit (
  id uuid primary key default gen_random_uuid(),
  actor_id uuid not null,
  alias_id uuid not null,
  action text not null check (action in ('insert', 'update')),
  before_value jsonb,
  after_value jsonb not null,
  created_at timestamptz not null default now()
);

alter table public.product_alias_write_audit enable row level security;
revoke all on public.product_alias_write_audit from public, anon, authenticated;
grant select on public.product_alias_write_audit to service_role;

create or replace function public.upsert_product_alias_governed(
  p_product_id uuid,
  p_alias text
)
returns public.product_aliases
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor uuid := auth.uid();
  v_alias text := btrim(regexp_replace(p_alias, '[[:space:]]+', ' ', 'g'));
  v_key text := lower(v_alias);
  v_name text;
  v_prior public.product_aliases;
  v_result public.product_aliases;
  v_count bigint;
begin
  if v_actor is null then
    raise exception 'AUTH_REQUIRED' using errcode = '28000';
  end if;
  if coalesce(public.get_user_role(v_actor), '') not in ('ADMIN', 'SUPER_ADMIN') then
    raise exception 'ALIAS_WRITE_FORBIDDEN' using errcode = '42501';
  end if;
  if p_product_id is null or v_alias is null or char_length(v_alias) not between 1 and 160 then
    raise exception 'INVALID_PRODUCT_ALIAS' using errcode = '22023';
  end if;

  -- Serialize governed alias writes against existing table writers during cutover.
  lock table public.product_aliases in share row exclusive mode;
  select p.name into v_name from public.products p where p.id = p_product_id for key share;
  if not found then
    raise exception 'PRODUCT_NOT_FOUND' using errcode = 'P0002';
  end if;
  select count(*) into v_count from public.product_aliases a
    where lower(btrim(regexp_replace(a.alias_text, '[[:space:]]+', ' ', 'g'))) = v_key;
  if v_count > 1 then
    raise exception 'PRODUCT_ALIAS_COLLISION' using errcode = '23505';
  end if;
  select * into v_prior from public.product_aliases a
    where lower(btrim(regexp_replace(a.alias_text, '[[:space:]]+', ' ', 'g'))) = v_key;
  if found then
    if v_prior.product_id is distinct from p_product_id then
      raise exception 'PRODUCT_ALIAS_COLLISION' using errcode = '23505';
    end if;
    if v_prior.alias_text = v_alias and v_prior.canonical_name = v_name then
      return v_prior;
    end if;
    update public.product_aliases a set alias_text = v_alias, canonical_name = v_name
      where a.id = v_prior.id returning * into v_result;
  else
    insert into public.product_aliases (alias_text, canonical_name, product_id)
      values (v_alias, v_name, p_product_id) returning * into v_result;
  end if;

  insert into public.product_alias_write_audit (actor_id, alias_id, action, before_value, after_value)
    values (v_actor, v_result.id, case when v_prior.id is null then 'insert' else 'update' end,
      case when v_prior.id is not null then to_jsonb(v_prior) end, to_jsonb(v_result));
  return v_result;
end;
$$;

revoke all on function public.upsert_product_alias_governed(uuid, text) from public, anon, authenticated;
grant execute on function public.upsert_product_alias_governed(uuid, text) to authenticated;

-- Keep the existing WhatsApp resolver aligned with the governed alias writer.
-- Forward replacement of the resolver only; preserve all resolution and evidence gates.
create or replace function public.whatsapp_resolve_governed_product_line(
  p_line jsonb,
  p_knowledge_snapshot_id uuid default null,
  p_company_id uuid default null,
  p_packet_id uuid default null
)
returns table (
  product_id uuid,
  sku text,
  product_name text,
  quantity numeric,
  uom text,
  pack_size text,
  moq numeric,
  moq_satisfied boolean,
  resolution_status text,
  match_method text,
  confidence numeric,
  unresolved_reasons text[],
  details jsonb
)
language plpgsql
stable
security definer
set search_path = pg_catalog, public
as $$
declare
  v_prod_id uuid;
  v_sku text;
  v_name text;
  v_raw_unit text;
  v_norm_unit text;
  v_raw_qty text;
  v_qty numeric;
  v_product public.products%rowtype;
  v_matches uuid[];
  v_reasons text[] := '{}'::text[];
  v_method text;
  v_moq numeric;
  v_moq_ok boolean := true;
  v_knowledge jsonb;
  v_know_sku text;
  v_status text;
  v_evidence_ids jsonb;
  v_valid_evidence_count integer := 0;
  v_authority record;
  v_has_b2b_authority boolean := false;
  v_b2b_valid_qty boolean;
begin
  if p_line is null or jsonb_typeof(p_line) <> 'object' then
    return query select
      null::uuid, null::text, null::text, null::numeric, null::text, null::text,
      null::numeric, false, 'UNRESOLVED'::text, 'INVALID_LINE_PAYLOAD'::text,
      0.0::numeric, array['invalid_line_payload']::text[], '{}'::jsonb;
    return;
  end if;

  -- 1. Quantity check: must be explicit current evidence, not merely AI numeric.
  v_status := lower(btrim(coalesce(p_line->>'status', '')));
  v_evidence_ids := case
    when jsonb_typeof(p_line->'evidence_ids') = 'array' then p_line->'evidence_ids'
    else '[]'::jsonb
  end;

  -- Validate referenced evidence belongs to this packet if packet_id provided
  if p_packet_id is not null and jsonb_array_length(v_evidence_ids) > 0 then
    select count(*) into v_valid_evidence_count
    from public.whatsapp_messages wm
    where wm.packet_id = p_packet_id
      and lower(wm.direction) = 'inbound'
      and wm.provider_message_id in (select jsonb_array_elements_text(v_evidence_ids));
  elsif p_packet_id is null and jsonb_array_length(v_evidence_ids) > 0 then
    v_valid_evidence_count := jsonb_array_length(v_evidence_ids);
  else
    v_valid_evidence_count := 0;
  end if;

  if jsonb_typeof(p_line->'quantity') = 'number' then
    v_qty := (p_line->>'quantity')::numeric;
    if v_qty <= 0 then
      v_qty := null;
      v_reasons := array_append(v_reasons, 'quantity_must_be_positive');
    end if;
  elsif jsonb_typeof(p_line->'quantity') = 'string' then
    v_raw_qty := btrim(p_line->>'quantity');
    begin
      v_qty := v_raw_qty::numeric;
      if v_qty <= 0 then
        v_qty := null;
        v_reasons := array_append(v_reasons, 'quantity_must_be_positive');
      end if;
    exception when others then
      v_qty := null;
      v_reasons := array_append(v_reasons, 'quantity_unparseable');
    end;
  else
    v_qty := null;
    v_reasons := array_append(v_reasons, 'missing_quantity');
  end if;

  -- DEFECT 2 FIX: AI-interpreted / inferred / default quantity without explicit fact or valid evidence must remain UNRESOLVED
  -- Furthermore, verify candidate quantity is deterministically proven from cited message body
  if v_qty is not null then
    if v_status in ('interpreted', 'inferred', 'suggested', 'default', 'unclear', 'unknown')
       or jsonb_array_length(v_evidence_ids) = 0
       or (p_packet_id is not null and v_valid_evidence_count = 0) then
      v_qty := null;
      v_reasons := array_append(v_reasons, 'quantity_not_evidence_proven');
    elsif p_packet_id is not null and jsonb_array_length(v_evidence_ids) > 0 then
      -- Deterministic value verification: check that cited message content actually contains this numeric quantity
      if not exists (
        select 1 from public.whatsapp_messages wm
        where wm.packet_id = p_packet_id
          and lower(wm.direction) = 'inbound'
          and wm.provider_message_id in (select jsonb_array_elements_text(v_evidence_ids))
          and (
            wm.content ~ ('(^|[^0-9])' || v_qty::text || '([^0-9]|$)')
            or wm.content ~ ('(^|[^0-9])' || replace(v_qty::text, '.0', '') || '([^0-9]|$)')
          )
      ) then
        v_qty := null;
        v_reasons := array_append(v_reasons, 'quantity_mismatch_with_evidence');
      end if;
    end if;
  end if;

  -- 2. Product resolution
  -- Step A: Try explicit product_id
  begin
    v_prod_id := nullif(p_line->>'product_id', '')::uuid;
  exception when others then
    v_prod_id := null;
  end;

  if v_prod_id is not null then
    select * into v_product from public.products p where p.id = v_prod_id and p.is_active = true;
    if found then
      v_method := 'EXACT_PRODUCT_ID';
    end if;
  end if;

  -- Step B: Try exact SKU match
  if v_product.id is null then
    v_sku := nullif(btrim(coalesce(p_line->>'sku', '')), '');
    if v_sku is not null then
      select coalesce(array_agg(p.id), '{}'::uuid[])
      into v_matches
      from public.products p
      where lower(btrim(p.sku)) = lower(v_sku)
        and p.is_active = true;

      if cardinality(v_matches) = 1 then
        select * into v_product from public.products p where p.id = v_matches[1];
        v_method := 'EXACT_SKU_MATCH';
      elsif cardinality(v_matches) > 1 then
        v_reasons := array_append(v_reasons, 'ambiguous_sku_multi_match');
      end if;
    end if;
  end if;

  -- Step C: Try exact product name match
  if v_product.id is null and not ('ambiguous_sku_multi_match' = any(v_reasons)) then
    v_name := nullif(btrim(coalesce(p_line->>'product_name', p_line->>'name', '')), '');
    if v_name is not null then
      select coalesce(array_agg(p.id), '{}'::uuid[])
      into v_matches
      from public.products p
      where lower(btrim(p.name)) = lower(v_name)
        and p.is_active = true;

      if cardinality(v_matches) = 1 then
        select * into v_product from public.products p where p.id = v_matches[1];
        v_method := 'EXACT_NAME_MATCH';
      elsif cardinality(v_matches) > 1 then
        v_reasons := array_append(v_reasons, 'ambiguous_product_name_multi_match');
      end if;
    end if;
  end if;

  -- Step D: Try approved governed alias match in public.product_aliases
  if v_product.id is null and v_name is not null and not ('ambiguous_product_name_multi_match' = any(v_reasons)) then
    select coalesce(array_agg(distinct pa.product_id), '{}'::uuid[])
    into v_matches
    from public.product_aliases pa
    join public.products p on p.id = pa.product_id
    where lower(btrim(regexp_replace(pa.alias_text, '[[:space:]]+', ' ', 'g')))
      = lower(btrim(regexp_replace(v_name, '[[:space:]]+', ' ', 'g')))
      and p.is_active = true;

    if cardinality(v_matches) = 1 then
      select * into v_product from public.products p where p.id = v_matches[1];
      v_method := 'APPROVED_GOVERNED_ALIAS';
    elsif cardinality(v_matches) > 1 then
      v_reasons := array_append(v_reasons, 'ambiguous_alias_multi_match');
    end if;
  end if;

  -- Step E: Try active intelligence knowledge snapshot terminology
  if v_product.id is null and v_name is not null and p_knowledge_snapshot_id is not null
     and not ('ambiguous_alias_multi_match' = any(v_reasons)) then
    select knowledge into v_knowledge
    from public.whatsapp_intelligence_knowledge_snapshots
    where id = p_knowledge_snapshot_id;

    if v_knowledge is not null then
      v_know_sku := nullif(btrim(coalesce(
        v_knowledge #>> array['terminology', v_name],
        v_knowledge #>> array['aliases', v_name],
        v_knowledge #>> array['sku_map', v_name],
        ''
      )), '');

      if v_know_sku is not null then
        select coalesce(array_agg(p.id), '{}'::uuid[])
        into v_matches
        from public.products p
        where (lower(btrim(p.sku)) = lower(v_know_sku) or lower(btrim(p.name)) = lower(v_know_sku))
          and p.is_active = true;

        if cardinality(v_matches) = 1 then
          select * into v_product from public.products p where p.id = v_matches[1];
          v_method := 'KNOWLEDGE_SNAPSHOT_TERMINOLOGY';
        elsif cardinality(v_matches) > 1 then
          v_reasons := array_append(v_reasons, 'ambiguous_knowledge_snapshot_multi_match');
        end if;
      end if;
    end if;
  end if;

  if v_product.id is null then
    if cardinality(v_reasons) = 0 or (cardinality(v_reasons) = 1 and v_reasons[1] in ('missing_quantity', 'quantity_not_evidence_proven', 'quantity_mismatch_with_evidence')) then
      v_reasons := array_append(v_reasons, 'unresolved_product');
    end if;
  end if;

  -- 3. Canonical B2B Authority & UOM / MOQ / Increment / Carton Validation
  v_raw_unit := nullif(lower(btrim(coalesce(p_line->>'unit', p_line->>'uom', p_line->>'packaging', ''))), '');

  if v_product.id is not null then
    -- Check Canonical B2B Authority if company_id is present
    if p_company_id is not null then
      select * into v_authority
      from public.customer_resolve_buyer_product_authority_v1(p_company_id, v_product.id);

      if v_authority.product_id is not null then
        v_has_b2b_authority := true;
        if not coalesce(v_authority.is_available, false) then
          v_reasons := array_append(v_reasons, 'product_not_available_for_buyer');
        end if;

        -- Validate UOM against canonical B2B pricing UOM and master data
        if v_raw_unit is null then
          v_reasons := array_append(v_reasons, 'unresolved_unit');
          v_norm_unit := null;
        else
          v_norm_unit := case v_raw_unit
            when 'box' then 'Box'
            when 'boxes' then 'Box'
            when 'carton' then 'Carton'
            when 'cartons' then 'Carton'
            when 'pack' then 'Pack'
            when 'packs' then 'Pack'
            when 'kg' then 'Kg'
            when 'kgs' then 'Kg'
            when 'piece' then 'Piece'
            when 'pieces' then 'Piece'
            when 'pcs' then 'Piece'
            when 'tray' then 'Tray'
            when 'trays' then 'Tray'
            when 'tin' then 'Tin'
            when 'tins' then 'Tin'
            else null
          end;

          if v_norm_unit is null then
            if lower(btrim(coalesce(v_authority.uom, ''))) = v_raw_unit then
              v_norm_unit := coalesce(v_authority.uom, 'Pack');
            elsif lower(btrim(coalesce(v_product.uom, ''))) = v_raw_unit then
              v_norm_unit := coalesce(v_product.uom, 'Pack');
            else
              v_reasons := array_append(v_reasons, 'invalid_or_ambiguous_uom');
            end if;
          end if;

          -- Carton check: "Carton" as text alone does not authorize carton semantics without min_carton_qty or packs_per_carton
          if v_norm_unit = 'Carton' and coalesce(v_authority.min_carton_qty, v_product.packs_per_carton, v_product.packs_per_master_carton) is null then
            v_reasons := array_append(v_reasons, 'carton_without_governed_carton_authority');
          end if;
        end if;

        -- Canonical MOQ & Increment Validation
        v_moq := v_authority.minimum_order_quantity;
        if v_qty is not null then
          v_b2b_valid_qty := public.customer_validate_order_quantity_v1(
            v_qty,
            v_authority.minimum_order_quantity,
            v_authority.order_increment,
            v_authority.min_carton_qty
          );

          if not v_b2b_valid_qty then
            v_moq_ok := false;
            v_reasons := array_append(v_reasons, 'violates_canonical_b2b_moq_or_increment_or_carton');
          end if;
        end if;
      else
        -- Company exists but has no approved B2B pricing / commercial authority for this product
        v_reasons := array_append(v_reasons, 'missing_approved_b2b_product_authority');
      end if;
    end if;

    -- Fallback master product validation if p_company_id was null (e.g. standalone test)
    if not v_has_b2b_authority then
      if v_raw_unit is null then
        v_reasons := array_append(v_reasons, 'unresolved_unit');
        v_norm_unit := null;
      else
        v_norm_unit := case v_raw_unit
          when 'box' then 'Box'
          when 'boxes' then 'Box'
          when 'carton' then 'Carton'
          when 'cartons' then 'Carton'
          when 'pack' then 'Pack'
          when 'packs' then 'Pack'
          when 'kg' then 'Kg'
          when 'kgs' then 'Kg'
          when 'piece' then 'Piece'
          when 'pieces' then 'Piece'
          when 'pcs' then 'Piece'
          when 'tray' then 'Tray'
          when 'trays' then 'Tray'
          when 'tin' then 'Tin'
          when 'tins' then 'Tin'
          else null
        end;

        if v_norm_unit is null then
          if lower(btrim(coalesce(v_product.uom, ''))) = v_raw_unit then
            v_norm_unit := coalesce(v_product.uom, 'Pack');
          else
            v_reasons := array_append(v_reasons, 'invalid_or_ambiguous_uom');
          end if;
        end if;

        if v_norm_unit = 'Carton' and coalesce(v_product.packs_per_carton, v_product.packs_per_master_carton) is null then
          v_reasons := array_append(v_reasons, 'carton_without_governed_carton_authority');
        end if;
      end if;

      v_moq := coalesce(v_product.moq_packs, v_product.moq, 1);
      if v_qty is not null and v_qty < v_moq then
        v_moq_ok := false;
        v_reasons := array_append(v_reasons, 'below_moq_carton_constraint');
      end if;
    end if;
  end if;

  if v_product.id is not null and v_qty is not null and v_norm_unit is not null and cardinality(v_reasons) = 0 then
    return query select
      v_product.id,
      v_product.sku,
      v_product.name,
      v_qty,
      v_norm_unit,
      v_product.pack_size,
      v_moq,
      v_moq_ok,
      'RESOLVED'::text,
      v_method,
      1.0::numeric,
      '{}'::text[],
      jsonb_build_object(
        'product_id', v_product.id,
        'sku', v_product.sku,
        'name', v_product.name,
        'quantity', v_qty,
        'uom', v_norm_unit,
        'pack_size', v_product.pack_size,
        'moq', v_moq,
        'moq_satisfied', v_moq_ok,
        'match_method', v_method,
        'has_b2b_authority', v_has_b2b_authority
      );
    return;
  elsif exists (select 1 from unnest(v_reasons) r where r like '%ambiguous%') then
    return query select
      v_product.id,
      v_product.sku,
      v_product.name,
      v_qty,
      v_norm_unit,
      v_product.pack_size,
      v_moq,
      v_moq_ok,
      'AMBIGUOUS'::text,
      coalesce(v_method, 'FAILED_PRODUCT_RESOLUTION'),
      0.5::numeric,
      v_reasons,
      jsonb_build_object('unresolved_reasons', to_jsonb(v_reasons), 'raw_line', p_line);
    return;
  else
    return query select
      v_product.id,
      v_product.sku,
      v_product.name,
      v_qty,
      v_norm_unit,
      v_product.pack_size,
      v_moq,
      v_moq_ok,
      'UNRESOLVED'::text,
      coalesce(v_method, 'FAILED_PRODUCT_RESOLUTION'),
      0.0::numeric,
      v_reasons,
      jsonb_build_object('unresolved_reasons', to_jsonb(v_reasons), 'raw_line', p_line);
    return;
  end if;
end;
$$;

revoke all on function public.whatsapp_resolve_governed_product_line(jsonb, uuid, uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.whatsapp_resolve_governed_product_line(jsonb, uuid, uuid, uuid)
  to service_role;
