-- Finish the approval step for catalogue price and MOQ drafts.
--
-- AI Studio proposes price and MOQ changes as drafts and Central approves them, but
-- approve_catalogue_pricing_draft and approve_catalogue_moq_draft ended in
-- approve_blocked_mapping_not_finalized: no approval ever reached product_pricing_rules or product_moq_rules.
--
-- Both now apply the draft in one transaction: lock the draft, check it, write the one rule it names, close the
-- draft and record the rule before and after in catalogue_approval_audit. Any failed check raises, so nothing is
-- written and the draft stays pending. The reviewer permission and the EXECUTE grants are unchanged, and
-- approve_catalogue_draft_internal is not touched: BOM drafts stay blocked.
--
-- This migration changes no price, MOQ or draft.

-- Shared start: reviewer check, row lock, status, scope and product. Returns the draft row.
create function public.catalogue_claim_rule_draft_v1(p_draft_table text, p_draft_id uuid, p_scope text)
returns jsonb
language plpgsql
security definer
set search_path to 'pg_catalog', 'public', 'pg_temp'
as $function$
declare
  v_draft jsonb;
  v_product_id uuid;
begin
  if not coalesce(public.is_catalogue_reviewer(), false) then
    raise exception 'Catalogue reviewer permission required';
  end if;
  if p_draft_table not in ('catalogue_pricing_drafts', 'catalogue_moq_drafts') then
    raise exception 'Unsupported draft table: %', p_draft_table;
  end if;

  execute format('select to_jsonb(t) from public.%I t where id = $1 for update', p_draft_table)
    using p_draft_id into v_draft;
  if v_draft is null then
    raise exception 'Draft not found: %.%', p_draft_table, p_draft_id;
  end if;
  if v_draft ->> 'status' <> 'pending_approval' then
    raise exception 'Only pending_approval drafts can be approved. Current status: %', v_draft ->> 'status';
  end if;
  if v_draft #>> '{payload,scope}' is distinct from p_scope then
    raise exception 'Unexpected draft scope: %', coalesce(v_draft #>> '{payload,scope}', '(none)') using errcode = '22023';
  end if;

  v_product_id := nullif(btrim(v_draft #>> '{payload,product_id}'), '')::uuid;
  if v_product_id is null then
    raise exception 'Draft requires product_id' using errcode = '22023';
  end if;
  -- One approval at a time per product, so two creates cannot both find the channel free.
  perform 1 from public.products p where p.id = v_product_id for update;
  if not found then
    raise exception 'Product not found for draft: %', v_product_id using errcode = '22023';
  end if;
  return v_draft;
end;
$function$;

-- Shared checks for the rule an update or delete names.
create function public.catalogue_check_rule_target_v1(p_draft jsonb, p_rule jsonb, p_channel_key text)
returns void
language plpgsql
immutable
set search_path to 'pg_catalog', 'pg_temp'
as $function$
begin
  if p_draft ->> 'target_record_id' is null then
    raise exception 'This draft must name the rule it changes' using errcode = '22023';
  end if;
  if p_rule is null then
    raise exception 'The rule this draft changes no longer exists' using errcode = '22023';
  end if;
  if p_rule ->> 'product_id' is distinct from lower(btrim(p_draft #>> '{payload,product_id}'))
     or p_rule ->> p_channel_key is distinct from lower(btrim(p_draft #>> array['payload', p_channel_key])) then
    raise exception 'The draft product or channel does not match the rule it changes' using errcode = '22023';
  end if;
  if (p_rule ->> 'updated_at')::timestamptz > (p_draft ->> 'submitted_at')::timestamptz then
    raise exception 'The live rule changed after this draft was submitted. Reject it and submit a new one'
      using errcode = '40001';
  end if;
end;
$function$;

-- Shared finish: close the draft and write the audit row.
create function public.catalogue_close_rule_draft_v1(
  p_draft_table text, p_draft jsonb, p_rule_id uuid, p_rule_before jsonb, p_rule_after jsonb, p_rule_table text)
returns jsonb
language plpgsql
security definer
set search_path to 'pg_catalog', 'public', 'pg_temp'
as $function$
declare
  v_draft_id uuid := (p_draft ->> 'id')::uuid;
  v_after jsonb;
  v_note text := format('Approved %s applied to public.%s', p_draft ->> 'operation', p_rule_table);
begin
  execute format(
    'update public.%I t set status = ''approved'', target_record_id = $2, reviewed_by = auth.uid(),
            reviewed_at = now(), review_notes = $3, updated_at = now()
      where id = $1 returning to_jsonb(t)', p_draft_table)
    using v_draft_id, p_rule_id, v_note into v_after;

  insert into public.catalogue_approval_audit
    (draft_table, draft_id, action, performed_by, payload_snapshot, before_snapshot, after_snapshot, notes)
  values
    (p_draft_table, v_draft_id, 'approved', auth.uid(), p_draft -> 'payload',
     p_draft || jsonb_build_object('live_rule', p_rule_before),
     v_after || jsonb_build_object('live_rule', p_rule_after), v_note);

  return jsonb_build_object('ok', true, 'action', 'approved', 'draft_table', p_draft_table,
    'draft_id', v_draft_id, 'target_record_id', p_rule_id);
end;
$function$;

create or replace function public.approve_catalogue_pricing_draft(draft_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  v_draft jsonb := public.catalogue_claim_rule_draft_v1('catalogue_pricing_drafts', $1, 'product_pricing_rule');
  v_payload jsonb := v_draft -> 'payload';
  v_op text := v_draft ->> 'operation';
  v_rule public.product_pricing_rules%rowtype;
  v_before jsonb;
begin
  if v_op = 'create' then
    v_rule.id := gen_random_uuid();
    v_rule.product_id := (v_payload ->> 'product_id')::uuid;
    v_rule.price_channel := nullif(lower(btrim(v_payload ->> 'price_channel')), '');
    v_rule.currency := 'INR';
    v_rule.source := 'catalogue_local';
    v_rule.tax_inclusive := false;
    v_rule.created_at := now();
    if v_rule.price_channel is null then
      raise exception 'Price draft requires price_channel' using errcode = '22023';
    end if;
    if exists (select 1 from public.product_pricing_rules p
                where p.product_id = v_rule.product_id and lower(btrim(p.price_channel)) = v_rule.price_channel) then
      raise exception 'This product already has a % price. Submit an update to that price instead', v_rule.price_channel
        using errcode = '23505';
    end if;
  elsif v_op in ('update', 'delete_request') then
    select * into v_rule from public.product_pricing_rules p
     where p.id = (v_draft ->> 'target_record_id')::uuid for update;
    v_before := case when found then to_jsonb(v_rule) end;
    perform public.catalogue_check_rule_target_v1(v_draft, v_before, 'price_channel');
    if v_op = 'delete_request' then
      delete from public.product_pricing_rules p where p.id = v_rule.id;
      return public.catalogue_close_rule_draft_v1('catalogue_pricing_drafts', v_draft, v_rule.id, v_before, null, 'product_pricing_rules');
    end if;
  else
    raise exception 'Unsupported price draft operation: %', v_op using errcode = '22023';
  end if;

  -- A key the draft leaves out keeps its value; a key sent as null clears it. Approval fields are never taken from the draft.
  if v_payload ? 'price_type' then v_rule.price_type := nullif(btrim(v_payload ->> 'price_type'), ''); end if;
  if v_payload ? 'base_price' then v_rule.base_price := (v_payload ->> 'base_price')::numeric; end if;
  if v_payload ? 'discount_percent' then v_rule.discount_percent := (v_payload ->> 'discount_percent')::numeric; end if;
  if v_payload ? 'calculated_price' then v_rule.calculated_price := (v_payload ->> 'calculated_price')::numeric; end if;
  if v_payload ? 'uom' then v_rule.uom := nullif(btrim(v_payload ->> 'uom'), ''); end if;
  if v_payload ? 'gst_rate' then v_rule.gst_rate := (v_payload ->> 'gst_rate')::numeric; end if;
  if v_payload ? 'valid_from' then v_rule.valid_from := nullif(v_payload ->> 'valid_from', '')::date; end if;
  if v_payload ? 'valid_until' then v_rule.valid_until := nullif(v_payload ->> 'valid_until', '')::date; end if;
  if v_payload ? 'notes' then v_rule.notes := v_payload ->> 'notes'; end if;
  v_rule.currency := coalesce(nullif(upper(btrim(v_payload ->> 'currency')), ''), v_rule.currency);
  v_rule.source := coalesce(nullif(btrim(v_payload ->> 'source'), ''), v_rule.source);
  v_rule.tax_inclusive := coalesce((v_payload ->> 'tax_inclusive')::boolean, v_rule.tax_inclusive);

  if v_rule.price_type is null or v_rule.price_type not in ('fixed_price', 'discount_from_mrp', 'quotation_based') then
    raise exception 'Unsupported price type: %', coalesce(v_rule.price_type, '(none)') using errcode = '22023';
  end if;
  if v_rule.price_type = 'quotation_based' then
    v_rule.base_price := null;
    v_rule.discount_percent := null;
    v_rule.calculated_price := null;
  else
    -- Written as "not (x > 0)" plus an upper bound so that NaN and infinity are refused too.
    if (v_rule.calculated_price > 0 and v_rule.calculated_price < 1000000000) is not true then
      raise exception 'The price must be above zero' using errcode = '22023';
    end if;
    if v_rule.price_type = 'fixed_price' and v_rule.base_price is distinct from v_rule.calculated_price then
      raise exception 'A fixed price must equal its base price' using errcode = '22023';
    end if;
    if v_rule.price_type = 'discount_from_mrp'
       and (v_rule.discount_percent >= 0 and v_rule.discount_percent < 100) is not true then
      raise exception 'A discount must be at least 0 and below 100 percent' using errcode = '22023';
    end if;
    if v_rule.uom is null then
      raise exception 'The price needs a selling unit' using errcode = '22023';
    end if;
    -- The Buyers app cannot show a B2B price whose GST rate is unknown.
    if v_rule.price_channel = 'b2b' and v_rule.gst_rate is null then
      raise exception 'A B2B price needs a GST rate' using errcode = '22023';
    end if;
  end if;
  if v_rule.gst_rate is not null and (v_rule.gst_rate >= 0 and v_rule.gst_rate <= 100) is not true then
    raise exception 'The GST rate must be between 0 and 100' using errcode = '22023';
  end if;
  if v_rule.valid_until < v_rule.valid_from then
    raise exception 'The price ends before it starts' using errcode = '22023';
  end if;

  v_rule.approval_status := 'approved';
  v_rule.approved_by := auth.uid();
  v_rule.approved_at := now();
  -- The write time, not the transaction start: catalogue_check_rule_target_v1 compares it with later drafts.
  v_rule.updated_at := clock_timestamp();

  if v_op = 'create' then
    insert into public.product_pricing_rules select v_rule.*;
  else
    update public.product_pricing_rules p set
      price_type = v_rule.price_type, base_price = v_rule.base_price, discount_percent = v_rule.discount_percent,
      calculated_price = v_rule.calculated_price, currency = v_rule.currency, uom = v_rule.uom,
      gst_rate = v_rule.gst_rate, tax_inclusive = v_rule.tax_inclusive, source = v_rule.source,
      approval_status = v_rule.approval_status, approved_by = v_rule.approved_by, approved_at = v_rule.approved_at,
      valid_from = v_rule.valid_from, valid_until = v_rule.valid_until, notes = v_rule.notes, updated_at = v_rule.updated_at
    where p.id = v_rule.id;
  end if;
  return public.catalogue_close_rule_draft_v1('catalogue_pricing_drafts', v_draft, v_rule.id, v_before, to_jsonb(v_rule), 'product_pricing_rules');
end;
$function$;

create or replace function public.approve_catalogue_moq_draft(draft_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  v_draft jsonb := public.catalogue_claim_rule_draft_v1('catalogue_moq_drafts', $1, 'product_moq_rule');
  v_payload jsonb := v_draft -> 'payload';
  v_op text := v_draft ->> 'operation';
  v_rule public.product_moq_rules%rowtype;
  v_step numeric;
  v_before jsonb;
begin
  if v_op = 'create' then
    v_rule.id := gen_random_uuid();
    v_rule.product_id := (v_payload ->> 'product_id')::uuid;
    v_rule.channel := nullif(lower(btrim(v_payload ->> 'channel')), '');
    v_rule.customer_type := nullif(btrim(v_payload ->> 'customer_type'), '');
    v_rule.moq_applicable := false;
    v_rule.allow_override := false;
    v_rule.created_at := now();
    if v_rule.channel is null then
      raise exception 'MOQ draft requires channel' using errcode = '22023';
    end if;
    -- The unique index treats two rules without a customer type as different, so check here.
    if exists (select 1 from public.product_moq_rules m
                where m.product_id = v_rule.product_id and lower(btrim(m.channel)) = v_rule.channel
                  and nullif(btrim(m.customer_type), '') is not distinct from v_rule.customer_type) then
      raise exception 'This product already has a % MOQ. Submit an update to that MOQ instead', v_rule.channel
        using errcode = '23505';
    end if;
  elsif v_op in ('update', 'delete_request') then
    select * into v_rule from public.product_moq_rules m
     where m.id = (v_draft ->> 'target_record_id')::uuid for update;
    v_before := case when found then to_jsonb(v_rule) end;
    perform public.catalogue_check_rule_target_v1(v_draft, v_before, 'channel');
    if v_op = 'delete_request' then
      delete from public.product_moq_rules m where m.id = v_rule.id;
      return public.catalogue_close_rule_draft_v1('catalogue_moq_drafts', v_draft, v_rule.id, v_before, null, 'product_moq_rules');
    end if;
    if v_payload ? 'customer_type'
       and nullif(btrim(v_payload ->> 'customer_type'), '') is distinct from nullif(btrim(v_rule.customer_type), '') then
      raise exception 'The draft customer type does not match the rule it changes' using errcode = '22023';
    end if;
  else
    raise exception 'Unsupported MOQ draft operation: %', v_op using errcode = '22023';
  end if;

  if v_payload ? 'moq_value' then v_rule.moq_value := (v_payload ->> 'moq_value')::numeric; end if;
  if v_payload ? 'moq_uom' then v_rule.moq_uom := nullif(btrim(v_payload ->> 'moq_uom'), ''); end if;
  if v_payload ? 'increment_value' then v_rule.increment_value := (v_payload ->> 'increment_value')::numeric; end if;
  if v_payload ? 'increment_uom' then v_rule.increment_uom := nullif(btrim(v_payload ->> 'increment_uom'), ''); end if;
  if v_payload ? 'min_carton_qty' then v_rule.min_carton_qty := (v_payload ->> 'min_carton_qty')::numeric; end if;
  if v_payload ? 'carton_logic' then v_rule.carton_logic := nullif(btrim(v_payload ->> 'carton_logic'), ''); end if;
  if v_payload ? 'notes' then v_rule.notes := v_payload ->> 'notes'; end if;
  v_rule.moq_applicable := coalesce((v_payload ->> 'moq_applicable')::boolean, v_rule.moq_applicable);
  v_rule.allow_override := coalesce((v_payload ->> 'allow_override')::boolean, v_rule.allow_override);

  if v_rule.moq_applicable then
    if v_rule.moq_value is null or v_rule.moq_uom is null then
      raise exception 'The MOQ needs a quantity and a unit' using errcode = '22023';
    end if;
  end if;
  if exists (select 1 from unnest(array[v_rule.moq_value, v_rule.increment_value, v_rule.min_carton_qty]) q
              where q is not null and (q > 0 and q < 1000000000) is not true) then
    raise exception 'MOQ, step and carton quantities must be above zero' using errcode = '22023';
  end if;
  -- Buyer lookups read the latest B2B rule whatever its customer type, so such a rule would apply to every buyer.
  if v_rule.channel = 'b2b' and nullif(btrim(v_rule.customer_type), '') is not null then
    raise exception 'A B2B MOQ cannot be limited to one customer type' using errcode = '22023';
  end if;
  -- Refuse a rule no order could ever meet, such as MOQ 5 in steps of 2 with cartons of 4. The step falls back to
  -- the product's own step, then 1, as in customer_resolve_buyer_product_authority_v1.
  select coalesce(v_rule.increment_value, p.increment_value, 1) into v_step
    from public.products p where p.id = v_rule.product_id;
  if v_rule.moq_applicable and v_step > 0 and v_rule.min_carton_qty is not null
     and mod(v_rule.moq_value, gcd(v_step, v_rule.min_carton_qty)) <> 0 then
    raise exception 'No quantity can satisfy this MOQ, step and carton quantity together' using errcode = '22023';
  end if;

  -- The write time, not the transaction start: catalogue_check_rule_target_v1 compares it with later drafts.
  v_rule.updated_at := clock_timestamp();
  if v_op = 'create' then
    insert into public.product_moq_rules select v_rule.*;
  else
    update public.product_moq_rules m set
      moq_applicable = v_rule.moq_applicable, allow_override = v_rule.allow_override, moq_value = v_rule.moq_value,
      moq_uom = v_rule.moq_uom, increment_value = v_rule.increment_value, increment_uom = v_rule.increment_uom,
      min_carton_qty = v_rule.min_carton_qty, carton_logic = v_rule.carton_logic, notes = v_rule.notes,
      updated_at = v_rule.updated_at
    where m.id = v_rule.id;
  end if;
  return public.catalogue_close_rule_draft_v1('catalogue_moq_drafts', v_draft, v_rule.id, v_before, to_jsonb(v_rule), 'product_moq_rules');
end;
$function$;

revoke all on function public.catalogue_claim_rule_draft_v1(text, uuid, text) from public, anon, authenticated;
revoke all on function public.catalogue_check_rule_target_v1(jsonb, jsonb, text) from public, anon, authenticated;
revoke all on function public.catalogue_close_rule_draft_v1(text, jsonb, uuid, jsonb, jsonb, text) from public, anon, authenticated;
revoke all on function public.approve_catalogue_pricing_draft(uuid) from public, anon;
revoke all on function public.approve_catalogue_moq_draft(uuid) from public, anon;
grant execute on function public.approve_catalogue_pricing_draft(uuid) to authenticated, service_role;
grant execute on function public.approve_catalogue_moq_draft(uuid) to authenticated, service_role;
