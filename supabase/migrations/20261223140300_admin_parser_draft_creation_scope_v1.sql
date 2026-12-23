-- C-03 / T28: Bind admin parser draft inserts to governed SO creation scope.

alter table public.sales_order_creation_scopes
  drop constraint if exists sales_order_creation_scopes_authority_check;

alter table public.sales_order_creation_scopes
  add constraint sales_order_creation_scopes_authority_check
  check (authority in (
    'CUSTOMER_CHECKOUT',
    'WHATSAPP_DRAFT_PROMOTION',
    'ADMIN_PARSER_DRAFT'
  ));

CREATE OR REPLACE FUNCTION public.assign_order_number_on_insert()
RETURNS trigger
LANGUAGE plpgsql
SET search_path=pg_catalog,public,auth
AS $$
DECLARE
  v_authority text;
  v_jwt_role text:=nullif(current_setting('request.jwt.claim.role',true),'');
  v_jwt_sub text:=nullif(current_setting('request.jwt.claim.sub',true),'');
BEGIN
  SELECT s.authority INTO v_authority
  FROM public.sales_order_creation_scopes s
  WHERE s.backend_pid=pg_backend_pid()
    AND s.transaction_id=txid_current();

  IF NEW.order_number IS NOT NULL AND btrim(NEW.order_number)<>'' THEN
    IF session_user='postgres'
       AND current_user='postgres'
       AND auth.uid() IS NULL
       AND v_jwt_role IS NULL
       AND v_jwt_sub IS NULL
       AND v_authority IS NULL THEN
      RETURN NEW;
    END IF;
    RAISE EXCEPTION 'SO_NUMBER_SERVER_ASSIGNED' USING ERRCODE='42501';
  END IF;

  IF v_authority NOT IN ('CUSTOMER_CHECKOUT','WHATSAPP_DRAFT_PROMOTION','ADMIN_PARSER_DRAFT') THEN
    RAISE EXCEPTION 'SALES_ORDER_CREATION_RPC_REQUIRED' USING ERRCODE='42501';
  END IF;

  NEW.order_number:=public.allocate_commercial_document_number_v1('SO');
  RETURN NEW;
END;
$$;

revoke all on function public.assign_order_number_on_insert() from public, anon, authenticated, service_role;

create or replace function public.admin_create_parser_order_draft_atomic_v1(
  p_company_id uuid,
  p_wamid text,
  p_status text,
  p_dispatch_urgency text,
  p_tracking_token text,
  p_total_weight_kg numeric,
  p_parser_confidence numeric,
  p_needs_clarification boolean,
  p_is_duplicate boolean,
  p_duplicate_of_order_id uuid,
  p_items jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_wamid text := nullif(btrim(coalesce(p_wamid, '')), '');
  v_order_id uuid;
  v_existing public.orders%rowtype;
  v_item jsonb;
begin
  if p_company_id is null or p_status is null or nullif(btrim(coalesce(p_tracking_token, '')), '') is null then
    raise exception 'ADMIN_PARSER_DRAFT_INPUT_REQUIRED' using errcode = '22023';
  end if;

  if v_wamid is not null then
    perform pg_advisory_xact_lock(hashtextextended('admin-parser-draft-wamid:' || v_wamid, 0));
    select * into v_existing from public.orders o where o.wamid = v_wamid limit 1;
    if found then
      return jsonb_build_object(
        'deduped', true,
        'order_id', v_existing.id,
        'company_id', v_existing.company_id,
        'status', v_existing.status,
        'total_weight_kg', v_existing.total_weight_kg,
        'parser_confidence', v_existing.parser_confidence,
        'needs_clarification', v_existing.needs_clarification,
        'is_duplicate', v_existing.is_duplicate,
        'duplicate_of_order_id', v_existing.duplicate_of_order_id
      );
    end if;
  end if;

  insert into public.sales_order_creation_scopes(backend_pid, transaction_id, authority)
  values (pg_backend_pid(), txid_current(), 'ADMIN_PARSER_DRAFT')
  on conflict (backend_pid, transaction_id) do update
    set authority = excluded.authority, created_at = statement_timestamp();

  -- MANUAL: an admin raises this order. WHATSAPP is reserved for orders promoted from a
  -- sales_order_drafts row, and its commercial snapshot refuses orders without one.
  insert into public.orders(
    company_id,
    order_origin,
    status,
    dispatch_urgency,
    tracking_token,
    total_weight_kg,
    parser_confidence,
    needs_clarification,
    is_duplicate,
    duplicate_of_order_id,
    wamid
  )
  values (
    p_company_id,
    'MANUAL',
    p_status,
    coalesce(nullif(btrim(p_dispatch_urgency), ''), 'standard'),
    btrim(p_tracking_token),
    p_total_weight_kg,
    p_parser_confidence,
    coalesce(p_needs_clarification, false),
    coalesce(p_is_duplicate, false),
    p_duplicate_of_order_id,
    v_wamid
  )
  returning id into v_order_id;

  delete from public.sales_order_creation_scopes
  where backend_pid = pg_backend_pid() and transaction_id = txid_current();

  if p_items is not null and jsonb_typeof(p_items) = 'array' then
    for v_item in select value from jsonb_array_elements(p_items) as t(value)
    loop
      if (v_item->>'product_id') is null then
        raise exception 'ADMIN_PARSER_DRAFT_ITEM_PRODUCT_REQUIRED' using errcode = '22023';
      end if;
      insert into public.order_items(order_id, product_id, quantity, weight_kg)
      values (
        v_order_id,
        (v_item->>'product_id')::uuid,
        coalesce(nullif(v_item->>'quantity', '')::numeric, 1),
        nullif(v_item->>'weight_kg', '')::numeric
      );
    end loop;
  end if;

  return jsonb_build_object(
    'deduped', false,
    'order_id', v_order_id,
    'company_id', p_company_id,
    'status', p_status,
    'total_weight_kg', p_total_weight_kg,
    'parser_confidence', p_parser_confidence,
    'needs_clarification', coalesce(p_needs_clarification, false),
    'is_duplicate', coalesce(p_is_duplicate, false),
    'duplicate_of_order_id', p_duplicate_of_order_id
  );
exception
  when unique_violation then
    delete from public.sales_order_creation_scopes
    where backend_pid = pg_backend_pid() and transaction_id = txid_current();
    if v_wamid is null then
      raise;
    end if;
    select * into v_existing from public.orders o where o.wamid = v_wamid limit 1;
    if not found then
      raise;
    end if;
    return jsonb_build_object(
      'deduped', true,
      'order_id', v_existing.id,
      'company_id', v_existing.company_id,
      'status', v_existing.status,
      'total_weight_kg', v_existing.total_weight_kg,
      'parser_confidence', v_existing.parser_confidence,
      'needs_clarification', v_existing.needs_clarification,
      'is_duplicate', v_existing.is_duplicate,
      'duplicate_of_order_id', v_existing.duplicate_of_order_id
    );
end;
$$;

revoke all on function public.admin_create_parser_order_draft_atomic_v1(
  uuid, text, text, text, text, numeric, numeric, boolean, boolean, uuid, jsonb
) from public, anon, authenticated;
grant execute on function public.admin_create_parser_order_draft_atomic_v1(
  uuid, text, text, text, text, numeric, numeric, boolean, boolean, uuid, jsonb
) to service_role;
