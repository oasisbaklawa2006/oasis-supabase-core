-- Core #675 buyer contract batch (QA-first, additive).
--
-- Scope (no commercial rules invented; every duration below is a single named,
-- changeable helper and is called out in the PR for owner confirmation):
--   1. buyer_notifications_v1 / mark_buyer_notification_read_v1 (per-user inbox;
--      built on the notifications_scoped_read RLS from 20261128010000).
--   2. Checkout quote expiry: customer_checkout_quote_issues + QUOTE_EXPIRED
--      enforcement in submit_customer_order_quoted_v1.
--   3. Dispatch date validation (DISPATCH_DATE_IN_PAST, vs current_date) and persisted
--      dispatch instructions in order_dispatch_instructions (the protected
--      public.orders table is deliberately NOT altered).
--   4. 48-hour idle draft expiry (no schema change on customer_order_drafts).
--   5. customer_order_status_v1: delivered / closed / cancelled / rejected stages.
--   6. Buyer support message threads.
-- Not in scope: storage.objects / support attachments, payment providers, offers,
-- GST/KYC/credit projections, Genie Edge error codes.

begin;

-- ---------------------------------------------------------------------------
-- 1. Buyer notifications (per-user read state; company broadcast rows are not
--    returned because their single is_read flag cannot be per-user).
-- ---------------------------------------------------------------------------
create or replace function public.buyer_notifications_v1(
  p_limit integer default 50,
  p_before timestamptz default null
)
returns table(
  notification_id uuid,
  notification_type text,
  message text,
  created_at timestamptz,
  is_read boolean
)
language plpgsql
stable
security definer
set search_path = pg_catalog, public, auth
as $$
declare
  v_uid uuid := auth.uid();
  v_company_id uuid;
begin
  if v_uid is null then
    raise exception 'AUTH_REQUIRED: authentication is required' using errcode = '28000';
  end if;
  v_company_id := public.customer_buyer_eligible_company_id();
  if v_company_id is null then
    raise exception 'BUYER_NOT_ELIGIBLE: approved buyer company context is required' using errcode = '42501';
  end if;
  if p_limit is null or p_limit < 1 or p_limit > 100 then
    raise exception 'VALIDATION_FAILED: limit must be between 1 and 100' using errcode = '22023';
  end if;

  return query
  select n.id, n.type, n.message, n.created_at, coalesce(n.is_read, false)
  from public.notifications n
  where n.company_id = v_company_id
    and n.user_id = v_uid
    and (p_before is null or n.created_at < p_before)
  order by n.created_at desc, n.id
  limit p_limit;
end;
$$;

create or replace function public.mark_buyer_notification_read_v1(p_notification_id uuid)
returns boolean
language plpgsql
volatile
security definer
set search_path = pg_catalog, public, auth
as $$
declare
  v_uid uuid := auth.uid();
  v_company_id uuid;
  v_rows integer;
begin
  if v_uid is null then
    raise exception 'AUTH_REQUIRED: authentication is required' using errcode = '28000';
  end if;
  v_company_id := public.customer_buyer_eligible_company_id();
  if v_company_id is null then
    raise exception 'BUYER_NOT_ELIGIBLE: approved buyer company context is required' using errcode = '42501';
  end if;
  if p_notification_id is null then
    raise exception 'VALIDATION_FAILED: notification id is required' using errcode = '22023';
  end if;

  update public.notifications n
     set is_read = true
   where n.id = p_notification_id
     and n.user_id = v_uid
     and n.company_id = v_company_id;
  get diagnostics v_rows = row_count;
  -- false for "not yours / not found": existence of other users' rows is not disclosed.
  return v_rows > 0;
end;
$$;

-- ---------------------------------------------------------------------------
-- 2/3/4. Time-bound helpers (single place to change a duration).
-- ---------------------------------------------------------------------------
create or replace function public.customer_checkout_quote_ttl_v1()
returns interval
language sql
immutable
set search_path = pg_catalog
as $$ select interval '30 minutes' $$;

create or replace function public.customer_draft_ttl_v1()
returns interval
language sql
immutable
set search_path = pg_catalog
as $$ select interval '48 hours' $$;

create table if not exists public.customer_checkout_quote_issues (
  company_id uuid not null,
  draft_id uuid not null,
  fingerprint text not null check (fingerprint ~ '^[0-9a-f]{32}$'),
  issued_at timestamptz not null default statement_timestamp(),
  expires_at timestamptz not null,
  primary key (company_id, draft_id, fingerprint),
  check (expires_at > issued_at)
);
alter table public.customer_checkout_quote_issues enable row level security;
revoke all on public.customer_checkout_quote_issues from public, anon, authenticated;

-- Last activity of a draft = latest of the draft row and any of its lines.
create or replace function public.customer_draft_last_activity_v1(p_draft_id uuid)
returns timestamptz
language sql
stable
set search_path = pg_catalog, public
as $$
  select greatest(
    d.updated_at,
    coalesce((select max(l.updated_at) from public.customer_order_draft_lines l where l.draft_id = d.id), d.updated_at)
  )
  from public.customer_order_drafts d
  where d.id = p_draft_id
$$;

-- Expire (clear lines + status 'cleared') every idle active draft of one company.
create or replace function public.customer_expire_stale_company_drafts_v1(p_company_id uuid)
returns integer
language plpgsql
volatile
security definer
set search_path = pg_catalog, public
as $$
declare
  v_draft record;
  v_count integer := 0;
begin
  -- Same lock order as every cart mutator (20261113125100): shared company advisory lock first, then the draft
  -- row. Try variant: a company with a buyer mid-edit is skipped (the next sweep retries it) rather than blocking
  -- the whole global sweep. Re-entrant, so get_customer_order_draft_v1 (which already holds it) always proceeds.
  if not pg_try_advisory_xact_lock(hashtextextended('customer_draft:' || p_company_id::text, 0)) then
    return 0;
  end if;
  for v_draft in
    select d.id, d.created_by
    from public.customer_order_drafts d
    where d.company_id = p_company_id
      and d.status = 'active'
      and public.customer_draft_last_activity_v1(d.id) < statement_timestamp() - public.customer_draft_ttl_v1()
    for update
  loop
    delete from public.customer_order_draft_lines l where l.draft_id = v_draft.id;
    update public.customer_order_drafts set status = 'cleared' where id = v_draft.id;
    -- 'CLEAR' is the only existing audit action that fits; the reason is in the detail.
    perform public.customer_order_draft_audit_v1(
      v_draft.id, p_company_id, v_draft.created_by, 'CLEAR',
      jsonb_build_object('reason', 'EXPIRED_IDLE_48H')
    );
    v_count := v_count + 1;
  end loop;
  return v_count;
end;
$$;

-- Operator/cron entry point: all companies. service_role only.
create or replace function public.customer_expire_stale_drafts_v1()
returns integer
language plpgsql
volatile
security definer
set search_path = pg_catalog, public
as $$
declare
  v_company uuid;
  v_total integer := 0;
begin
  for v_company in
    select distinct d.company_id from public.customer_order_drafts d where d.status = 'active'
  loop
    v_total := v_total + public.customer_expire_stale_company_drafts_v1(v_company);
  end loop;
  return v_total;
end;
$$;

-- Read-only countdown for the buyer app.
create or replace function public.customer_order_draft_expiry_v1()
returns table(draft_id uuid, last_activity_at timestamptz, expires_at timestamptz)
language plpgsql
stable
security definer
set search_path = pg_catalog, public, auth
as $$
declare
  v_company_id uuid;
begin
  if auth.uid() is null then
    raise exception 'AUTH_REQUIRED: authentication is required' using errcode = '28000';
  end if;
  v_company_id := public.customer_buyer_eligible_company_id();
  if v_company_id is null then
    raise exception 'BUYER_NOT_ELIGIBLE: approved buyer company context is required' using errcode = '42501';
  end if;
  return query
  select d.id,
         public.customer_draft_last_activity_v1(d.id),
         public.customer_draft_last_activity_v1(d.id) + public.customer_draft_ttl_v1()
  from public.customer_order_drafts d
  where d.company_id = v_company_id and d.status = 'active';
end;
$$;

-- get_customer_order_draft_v1: identical to the prior definition except that
-- idle drafts are expired (lazily) before the active draft is resolved.
create or replace function public.get_customer_order_draft_v1()
returns table(draft_id uuid, company_id uuid, status text, readiness_status text, readiness_issues jsonb, line_id uuid, product_id uuid, quantity numeric, unit_price_snapshot numeric, currency_snapshot text, uom_snapshot text, sku_snapshot text, product_name_snapshot text)
language plpgsql
security definer
set search_path = pg_catalog, public, auth
as $$
declare
  v_uid uuid := auth.uid();
  v_company_id uuid;
  v_draft_id uuid;
begin
  if v_uid is null then
    raise exception 'AUTH_REQUIRED: authentication is required'
      using errcode = '28000';
  end if;

  v_company_id := public.customer_buyer_eligible_company_id();
  if v_company_id is null then
    raise exception 'BUYER_NOT_ELIGIBLE: approved buyer company context is required'
      using errcode = '42501';
  end if;

  perform pg_advisory_xact_lock(
    hashtextextended('customer_draft:' || v_company_id::text, 0)
  );

  perform public.customer_expire_stale_company_drafts_v1(v_company_id);

  select d.id into v_draft_id
  from public.customer_order_drafts d
  where d.company_id = v_company_id and d.status = 'active'
  limit 1;

  if v_draft_id is null then
    insert into public.customer_order_drafts (company_id, created_by, status)
    values (v_company_id, v_uid, 'active')
    returning id into v_draft_id;

    perform public.customer_order_draft_audit_v1(v_draft_id, v_company_id, v_uid, 'CREATE', '{}'::jsonb);
    perform public.customer_recompute_draft_readiness_v1(v_draft_id);
  end if;

  return query
  select
    d.id,
    d.company_id,
    d.status,
    d.readiness_status,
    d.readiness_issues,
    l.id,
    l.product_id,
    l.quantity,
    l.unit_price_snapshot,
    l.currency_snapshot,
    l.uom_snapshot,
    l.sku_snapshot,
    l.product_name_snapshot
  from public.customer_order_drafts d
  left join public.customer_order_draft_lines l on l.draft_id = d.id
  where d.id = v_draft_id
  order by l.created_at, l.id;
end;
$$;

-- ---------------------------------------------------------------------------
-- 2. Checkout quote with expires_at. The fingerprint is unchanged (md5 of the
--    commercial payload, computed BEFORE expires_at is attached) so existing
--    approval/replay semantics hold. A quote that has expired is re-issued with a
--    fresh window only by calling this function again.
-- ---------------------------------------------------------------------------
create or replace function public.customer_checkout_quote_v1()
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, auth, extensions
as $$
declare
  v_uid uuid := auth.uid(); v_company_id uuid; v_draft public.customer_order_drafts%rowtype;
  v_line record; v_auth record; v_snapshot jsonb := '[]'::jsonb; v_total numeric := 0; v_advance numeric; v_quote jsonb;
  v_fingerprint text; v_expires timestamptz;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED' using errcode = '28000'; end if;
  v_company_id := public.customer_buyer_eligible_company_id();
  if v_company_id is null then raise exception 'BUYER_NOT_ELIGIBLE' using errcode = '42501'; end if;
  select * into v_draft from public.customer_order_drafts d where d.company_id = v_company_id and d.status = 'active'
  order by d.updated_at desc, d.created_at desc, d.id limit 1;
  if not found then raise exception 'DRAFT_NOT_FOUND' using errcode = 'P0002'; end if;
  if public.customer_draft_last_activity_v1(v_draft.id) < statement_timestamp() - public.customer_draft_ttl_v1() then
    raise exception 'DRAFT_EXPIRED' using errcode = '22023';
  end if;
  if v_draft.readiness_status is distinct from 'ready' then raise exception 'DRAFT_NOT_READY' using errcode = '22023'; end if;
  for v_line in select l.* from public.customer_order_draft_lines l where l.draft_id = v_draft.id order by l.product_id, l.id loop
    select * into v_auth from public.customer_resolve_buyer_product_authority_v1(v_company_id, v_line.product_id);
    if not coalesce(v_auth.is_available, false) then raise exception 'PRODUCT_UNAVAILABLE' using errcode = '22023'; end if;
    if not public.customer_validate_order_quantity_v1(v_line.quantity, v_auth.minimum_order_quantity, v_auth.order_increment, v_auth.min_carton_qty)
    then raise exception 'QUANTITY_RULE_VIOLATION' using errcode = '22023'; end if;
    if v_line.quantity is null or v_line.quantity <= 0 or v_auth.selling_price is null or v_auth.selling_price <= 0
       or nullif(btrim(v_auth.currency), '') is null or nullif(btrim(v_auth.uom), '') is null
       or v_auth.gst_rate is null or v_auth.gst_rate < 0 or v_auth.gst_rate > 100 or v_auth.tax_inclusive is null
       or nullif(btrim(v_auth.sku), '') is null or nullif(btrim(v_auth.product_name), '') is null
    then raise exception 'CHECKOUT_COMMERCIAL_AUTHORITY_INCOMPLETE' using errcode = '22023'; end if;
    v_snapshot := v_snapshot || jsonb_build_array(jsonb_build_object(
      'product_id', v_line.product_id, 'quantity', v_line.quantity, 'selling_price', v_auth.selling_price, 'currency', v_auth.currency,
      'uom', v_auth.uom, 'gst_rate', v_auth.gst_rate, 'tax_inclusive', v_auth.tax_inclusive, 'sku', v_auth.sku, 'product_name', v_auth.product_name,
      'minimum_order_quantity', v_auth.minimum_order_quantity, 'order_increment', v_auth.order_increment, 'min_carton_qty', v_auth.min_carton_qty));
    v_total := v_total + (v_line.quantity * v_auth.selling_price *
      case when v_auth.tax_inclusive then 1::numeric else 1::numeric + (v_auth.gst_rate / 100::numeric) end);
  end loop;
  if jsonb_array_length(v_snapshot) = 0 then raise exception 'CHECKOUT_SNAPSHOT_INVALID' using errcode = '22023'; end if;
  v_total := round(v_total, 2);
  if v_total <= 0 then raise exception 'CHECKOUT_TOTAL_INVALID' using errcode = '22023'; end if;
  v_advance := public.calculate_sales_order_advance_v1(v_total);
  if v_advance <= 0 then raise exception 'CHECKOUT_ADVANCE_INVALID' using errcode = '22023'; end if;
  v_quote := jsonb_build_object('draft_id', v_draft.id, 'lines', v_snapshot, 'sales_order_value', v_total, 'advance_required', v_advance);
  v_fingerprint := md5(v_quote::text);

  insert into public.customer_checkout_quote_issues as qi (company_id, draft_id, fingerprint, issued_at, expires_at)
  values (v_company_id, v_draft.id, v_fingerprint, statement_timestamp(), statement_timestamp() + public.customer_checkout_quote_ttl_v1())
  on conflict (company_id, draft_id, fingerprint) do update
    set issued_at = excluded.issued_at, expires_at = excluded.expires_at
    where qi.expires_at <= statement_timestamp()
  returning qi.expires_at into v_expires;
  if v_expires is null then
    select qi.expires_at into v_expires from public.customer_checkout_quote_issues qi
     where qi.company_id = v_company_id and qi.draft_id = v_draft.id and qi.fingerprint = v_fingerprint;
  end if;

  return v_quote || jsonb_build_object('fingerprint', v_fingerprint, 'expires_at', v_expires);
end;
$$;

-- ---------------------------------------------------------------------------
-- 3. Dispatch instructions (separate table; public.orders is not altered).
-- ---------------------------------------------------------------------------
create table if not exists public.order_dispatch_instructions (
  order_id uuid primary key references public.orders(id) on delete cascade,
  company_id uuid not null,
  instructions text not null check (length(btrim(instructions)) between 1 and 500),
  created_by uuid not null,
  created_at timestamptz not null default statement_timestamp()
);
alter table public.order_dispatch_instructions enable row level security;
revoke all on public.order_dispatch_instructions from public, anon, authenticated;
grant select on public.order_dispatch_instructions to authenticated;
drop policy if exists order_dispatch_instructions_staff_read on public.order_dispatch_instructions;
create policy order_dispatch_instructions_staff_read on public.order_dispatch_instructions
  for select to authenticated using (public.is_internal_staff(auth.uid()));

create or replace function public.customer_order_dispatch_instructions_v1()
returns table(order_id uuid, instructions text, created_at timestamptz)
language plpgsql
stable
security definer
set search_path = pg_catalog, public, auth
as $$
declare
  v_company_id uuid;
begin
  if auth.uid() is null then
    raise exception 'AUTH_REQUIRED: authentication is required' using errcode = '28000';
  end if;
  v_company_id := public.customer_buyer_eligible_company_id();
  if v_company_id is null then
    raise exception 'BUYER_NOT_ELIGIBLE: approved buyer company context is required' using errcode = '42501';
  end if;
  return query
  select i.order_id, i.instructions, i.created_at
  from public.order_dispatch_instructions i
  where i.company_id = v_company_id
  order by i.created_at desc, i.order_id;
end;
$$;

-- submit_customer_order_quoted_v1: the 3-argument signature and the pinned body
-- structure (advisory lock before draft FOR UPDATE, fingerprint replay, snapshot
-- comparison) are preserved byte-for-byte from the prior definition; ONLY these
-- checks are inserted after the idempotent-replay branch:
--   * DISPATCH_DATE_IN_PAST   (date strictly before current_date; replays exempt)
--   * DRAFT_EXPIRED           (idle > customer_draft_ttl_v1())
--   * QUOTE_CHANGED_REFRESH_REQUIRED if the approved fingerprint was never issued
--     for this draft, QUOTE_EXPIRED if its window has passed.
CREATE OR REPLACE FUNCTION public.submit_customer_order_quoted_v1(p_idempotency_key text, p_quote_fingerprint text, p_requested_dispatch_date date DEFAULT NULL::date)
 RETURNS TABLE(order_id uuid, order_number text, sales_order_value numeric, advance_required numeric, draft_id uuid, is_duplicate_submission boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'auth', 'extensions'
AS $function$
DECLARE v_company_id uuid; v_draft_id uuid; v_quote jsonb; v_result record; v_final_lines jsonb; v_expires timestamptz;
BEGIN
 IF auth.uid() IS NULL THEN RAISE EXCEPTION 'AUTH_REQUIRED' USING ERRCODE='28000'; END IF;
 IF p_quote_fingerprint IS NULL OR p_quote_fingerprint !~ '^[0-9a-f]{32}$' THEN RAISE EXCEPTION 'QUOTE_APPROVAL_REQUIRED' USING ERRCODE='22023'; END IF;
 v_company_id:=public.customer_buyer_eligible_company_id();
 IF v_company_id IS NULL THEN RAISE EXCEPTION 'COMPANY_ACCESS_REQUIRED' USING ERRCODE='42501'; END IF;
 IF coalesce(btrim(p_idempotency_key),'')='' THEN RAISE EXCEPTION 'VALIDATION_FAILED' USING ERRCODE='22023'; END IF;
 -- Same advisory lock, same order (advisory then draft row) as the canonical writer: no lock-order inversion.
 PERFORM pg_advisory_xact_lock(hashtextextended('customer_checkout:'||v_company_id::text||':'||btrim(p_idempotency_key),0));
 -- Replay is allowed only for the SAME approved commercial quote.
 -- Reconstruct its fingerprint from the immutable order snapshot and promoted draft.
 -- Never use live catalogue prices for replay: they may have changed since approval.
 IF EXISTS (SELECT 1 FROM public.orders o WHERE o.company_id=v_company_id AND o.order_origin='CUSTOMER_APP'
            AND o.checkout_idempotency_key=btrim(p_idempotency_key)) THEN
   SELECT jsonb_build_object('draft_id',d.id,
     -- The quote sorts lines by product UUID; the canonical writer stores them in unspecified scan order.
     -- Normalize the immutable stored snapshot before reconstructing the original fingerprint.
     'lines',(SELECT coalesce(jsonb_agg(s.line ORDER BY (s.line->>'product_id')::uuid),'[]'::jsonb)
              FROM jsonb_array_elements(o.checkout_snapshot) AS s(line)),
     'sales_order_value',o.sales_order_value,'advance_required',o.advance_required)
   INTO v_quote FROM public.orders o
   JOIN public.customer_order_drafts d ON d.promoted_order_id=o.id AND d.company_id=v_company_id
   WHERE o.company_id=v_company_id AND o.order_origin='CUSTOMER_APP'
     AND o.checkout_idempotency_key=btrim(p_idempotency_key);
   IF v_quote IS NULL OR md5(v_quote::text) IS DISTINCT FROM p_quote_fingerprint
   THEN RAISE EXCEPTION 'QUOTE_CHANGED_REFRESH_REQUIRED' USING ERRCODE='22023'; END IF;
   RETURN QUERY SELECT * FROM public.submit_customer_order_v1(p_idempotency_key,p_requested_dispatch_date);
   RETURN;
 END IF;
 IF p_requested_dispatch_date IS NOT NULL AND p_requested_dispatch_date < current_date
 THEN RAISE EXCEPTION 'DISPATCH_DATE_IN_PAST' USING ERRCODE='22023'; END IF;
 SELECT d.id INTO v_draft_id FROM public.customer_order_drafts d WHERE d.company_id=v_company_id AND d.status='active'
 ORDER BY d.updated_at DESC,d.created_at DESC,d.id LIMIT 1 FOR UPDATE;
 IF v_draft_id IS NULL THEN RAISE EXCEPTION 'DRAFT_NOT_FOUND' USING ERRCODE='P0002'; END IF;
 IF public.customer_draft_last_activity_v1(v_draft_id) < statement_timestamp() - public.customer_draft_ttl_v1()
 THEN RAISE EXCEPTION 'DRAFT_EXPIRED' USING ERRCODE='22023'; END IF;
 SELECT qi.expires_at INTO v_expires FROM public.customer_checkout_quote_issues qi
  WHERE qi.company_id=v_company_id AND qi.draft_id=v_draft_id AND qi.fingerprint=p_quote_fingerprint;
 IF v_expires IS NULL THEN RAISE EXCEPTION 'QUOTE_CHANGED_REFRESH_REQUIRED' USING ERRCODE='22023'; END IF;
 IF v_expires <= statement_timestamp() THEN RAISE EXCEPTION 'QUOTE_EXPIRED' USING ERRCODE='22023'; END IF;
 PERFORM public.customer_recompute_draft_readiness_v1(v_draft_id);
 IF NOT EXISTS (SELECT 1 FROM public.customer_order_drafts d WHERE d.id=v_draft_id AND d.status='active' AND d.readiness_status='ready')
 THEN RAISE EXCEPTION 'DRAFT_NOT_READY' USING ERRCODE='22023'; END IF;
 v_quote:=public.customer_checkout_quote_v1();
 IF v_quote->>'draft_id' IS DISTINCT FROM v_draft_id::text OR v_quote->>'fingerprint' IS DISTINCT FROM p_quote_fingerprint
 THEN RAISE EXCEPTION 'QUOTE_CHANGED_REFRESH_REQUIRED' USING ERRCODE='22023'; END IF;
 SELECT * INTO v_result FROM public.submit_customer_order_v1(p_idempotency_key,p_requested_dispatch_date);
 -- The canonical writer re-resolves prices and taxes after the quote check. Validate the
 -- ENTIRE persisted immutable commercial snapshot: offsetting price changes can leave totals equal.
 -- Any mismatch raises an exception and rolls back the order, items, and draft promotion.
 IF v_result.order_id IS NULL OR v_result.draft_id IS DISTINCT FROM v_draft_id
    OR v_result.is_duplicate_submission IS DISTINCT FROM false
 THEN RAISE EXCEPTION 'QUOTE_CHANGED_REFRESH_REQUIRED' USING ERRCODE='22023'; END IF;
 SELECT coalesce(jsonb_agg(s.line ORDER BY (s.line->>'product_id')::uuid),'[]'::jsonb)
   INTO v_final_lines
   FROM public.orders o
   CROSS JOIN LATERAL jsonb_array_elements(o.checkout_snapshot) AS s(line)
   WHERE o.id=v_result.order_id AND o.company_id=v_company_id AND o.order_origin='CUSTOMER_APP';
 IF v_final_lines IS DISTINCT FROM (v_quote->'lines')
    OR v_result.sales_order_value IS DISTINCT FROM (v_quote->>'sales_order_value')::numeric
    OR v_result.advance_required IS DISTINCT FROM (v_quote->>'advance_required')::numeric
 THEN RAISE EXCEPTION 'QUOTE_CHANGED_REFRESH_REQUIRED' USING ERRCODE='22023'; END IF;
 RETURN QUERY SELECT v_result.order_id,v_result.order_number,v_result.sales_order_value,
   v_result.advance_required,v_result.draft_id,v_result.is_duplicate_submission;
END $function$;

-- Wrapper that persists dispatch instructions atomically with the order. The existing
-- 3-argument RPC above keeps its exact signature (pinned by existing contract tests).
create or replace function public.submit_customer_order_quoted_with_instructions_v1(
  p_idempotency_key text,
  p_quote_fingerprint text,
  p_requested_dispatch_date date default null,
  p_dispatch_instructions text default null
)
returns table(order_id uuid, order_number text, sales_order_value numeric, advance_required numeric, draft_id uuid, is_duplicate_submission boolean)
language plpgsql
volatile
security definer
set search_path = pg_catalog, public, auth
as $$
declare
  v_instructions text := nullif(btrim(coalesce(p_dispatch_instructions, '')), '');
  v_company_id uuid;
  v_row record;
begin
  if auth.uid() is null then
    raise exception 'AUTH_REQUIRED' using errcode = '28000';
  end if;
  if v_instructions is not null and (length(v_instructions) > 500 or v_instructions ~ '[[:cntrl:]]') then
    raise exception 'DISPATCH_INSTRUCTIONS_INVALID' using errcode = '22023';
  end if;
  v_company_id := public.customer_buyer_eligible_company_id();

  select * into v_row
  from public.submit_customer_order_quoted_v1(p_idempotency_key, p_quote_fingerprint, p_requested_dispatch_date);

  -- First write wins; a replay never overwrites instructions already stored for the order.
  if v_instructions is not null and v_company_id is not null then
    insert into public.order_dispatch_instructions (order_id, company_id, instructions, created_by)
    values (v_row.order_id, v_company_id, v_instructions, auth.uid())
    on conflict on constraint order_dispatch_instructions_pkey do nothing;
  end if;

  return query select v_row.order_id, v_row.order_number, v_row.sales_order_value,
    v_row.advance_required, v_row.draft_id, v_row.is_duplicate_submission;
end;
$$;

-- ---------------------------------------------------------------------------
-- 5. Order timeline: explicit terminal stages (existing mappings unchanged).
-- ---------------------------------------------------------------------------
create or replace function public.customer_order_status_v1()
returns table(order_id uuid, order_number text, customer_stage text, payment_stage text, order_value numeric, total_weight_kg numeric, requested_dispatch_date date, promised_dispatch_date date, tracking_number text, courier_name text, created_at timestamptz, updated_at timestamptz)
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  with eligible_company as (
    select public.customer_buyer_eligible_company_id() as company_id
  )
  select
    o.id as order_id,
    o.order_number,
    case
      when o.status in ('draft', 'submitted') then 'order_received'
      when o.status in ('awaiting_advance', 'awaiting_payment') then 'payment_pending'
      when o.status in ('manufacturing', 'in_production') then 'in_production'
      when o.status in ('assembled', 'packing') then 'packing'
      when o.status in ('packed_ready', 'cleared_for_dispatch') then 'ready_for_dispatch'
      when o.status = 'dispatched' then 'dispatched'
      when lower(o.status) = 'delivered' then 'delivered'
      when lower(o.status) = 'closed' then 'closed'
      when lower(o.status) in ('cancelled', 'canceled') then 'cancelled'
      when lower(o.status) = 'rejected' then 'rejected'
      else 'processing'
    end as customer_stage,
    case
      when o.payment_status in ('paid', 'advance_paid', 'verified_advance') then 'paid_or_verified'
      when o.payment_status in ('on_credit', 'short_term_credit') then 'credit_approved'
      when o.payment_status in ('under_review', 'awaiting_verification') then 'under_review'
      else 'payment_pending'
    end as payment_stage,
    o.sales_order_value as order_value,
    o.total_weight_kg,
    o.requested_dispatch_date,
    coalesce(o.admin_promised_date, o.system_estimated_date, o.estimated_despatch_date) as promised_dispatch_date,
    case when o.status = 'dispatched' then nullif(btrim(o.tracking_number), '') end as tracking_number,
    case when o.status = 'dispatched' then nullif(btrim(o.courier_name), '') end as courier_name,
    o.created_at,
    greatest(o.created_at, coalesce(o.closed_at, o.created_at), coalesce(o.finance_verified_at, o.created_at)) as updated_at
  from public.orders o
  join eligible_company ec on ec.company_id is not null and ec.company_id = o.company_id
  where coalesce(o.is_waste, false) is false
    and coalesce(o.is_duplicate, false) is false
  order by o.created_at desc, o.id;
$$;

-- ---------------------------------------------------------------------------
-- 6. Buyer support message threads (buyer RPC access only; no direct table writes).
-- ---------------------------------------------------------------------------
create table if not exists public.support_ticket_messages (
  id uuid primary key default gen_random_uuid(),
  ticket_id uuid not null references public.support_tickets(id) on delete cascade,
  company_id uuid not null,
  author_user_id uuid not null,
  author_kind text not null check (author_kind in ('buyer', 'staff')),
  body text not null check (length(btrim(body)) between 1 and 4000),
  idempotency_key text check (idempotency_key is null or length(idempotency_key) between 1 and 200),
  created_at timestamptz not null default statement_timestamp()
);
create unique index if not exists uq_support_ticket_messages_idempotency
  on public.support_ticket_messages (ticket_id, author_user_id, idempotency_key)
  where idempotency_key is not null;
create index if not exists idx_support_ticket_messages_ticket_created
  on public.support_ticket_messages (ticket_id, created_at, id);
alter table public.support_ticket_messages enable row level security;
revoke all on public.support_ticket_messages from public, anon, authenticated;
grant select on public.support_ticket_messages to authenticated;
drop policy if exists support_ticket_messages_staff_read on public.support_ticket_messages;
create policy support_ticket_messages_staff_read on public.support_ticket_messages
  for select to authenticated using (public.is_internal_staff(auth.uid()));

create or replace function public.buyer_support_messages_v1(p_ticket_id uuid)
returns table(message_id uuid, author_kind text, body text, created_at timestamptz)
language plpgsql
stable
security definer
set search_path = pg_catalog, public, auth
as $$
declare
  v_company_id uuid;
begin
  if auth.uid() is null then
    raise exception 'AUTH_REQUIRED: authentication is required' using errcode = '28000';
  end if;
  v_company_id := public.customer_buyer_eligible_company_id();
  if v_company_id is null then
    raise exception 'BUYER_NOT_ELIGIBLE: approved buyer company context is required' using errcode = '42501';
  end if;
  if p_ticket_id is null or not exists (
    select 1 from public.support_tickets t where t.id = p_ticket_id and t.company_id = v_company_id
  ) then
    raise exception 'SUPPORT_TICKET_NOT_FOUND' using errcode = 'P0002';
  end if;
  return query
  select m.id, m.author_kind, m.body, m.created_at
  from public.support_ticket_messages m
  where m.ticket_id = p_ticket_id and m.company_id = v_company_id
  order by m.created_at, m.id;
end;
$$;

create or replace function public.buyer_support_post_message_v1(
  p_ticket_id uuid,
  p_body text,
  p_idempotency_key text
)
returns table(message_id uuid, is_duplicate_submission boolean)
language plpgsql
volatile
security definer
set search_path = pg_catalog, public, auth
as $$
declare
  v_uid uuid := auth.uid();
  v_company_id uuid;
  v_body text := btrim(coalesce(p_body, ''));
  v_key text := btrim(coalesce(p_idempotency_key, ''));
  v_status text;
  v_existing public.support_ticket_messages%rowtype;
  v_new uuid;
begin
  if v_uid is null then
    raise exception 'AUTH_REQUIRED: authentication is required' using errcode = '28000';
  end if;
  v_company_id := public.customer_buyer_eligible_company_id();
  if v_company_id is null then
    raise exception 'BUYER_NOT_ELIGIBLE: approved buyer company context is required' using errcode = '42501';
  end if;
  if v_key = '' or length(v_key) > 200 then
    raise exception 'SUPPORT_MESSAGE_IDEMPOTENCY_KEY_REQUIRED' using errcode = '22023';
  end if;
  if length(v_body) < 1 or length(v_body) > 4000 or v_body ~ '[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]' then
    raise exception 'SUPPORT_MESSAGE_INVALID' using errcode = '22023';
  end if;

  select t.status into v_status
  from public.support_tickets t
  where t.id = p_ticket_id and t.company_id = v_company_id;
  if not found then
    raise exception 'SUPPORT_TICKET_NOT_FOUND' using errcode = 'P0002';
  end if;
  if lower(coalesce(v_status, '')) in ('resolved', 'closed', 'rejected', 'cancelled', 'canceled') then
    raise exception 'SUPPORT_TICKET_CLOSED' using errcode = '22023';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(
    'buyer-support-message:' || p_ticket_id::text || ':' || v_uid::text || ':' || v_key, 0));

  select * into v_existing from public.support_ticket_messages m
   where m.ticket_id = p_ticket_id and m.author_user_id = v_uid and m.idempotency_key = v_key;
  if found then
    if v_existing.body is distinct from v_body then
      raise exception 'SUPPORT_MESSAGE_IDEMPOTENCY_CONFLICT' using errcode = 'P0001';
    end if;
    return query select v_existing.id, true;
    return;
  end if;

  insert into public.support_ticket_messages (ticket_id, company_id, author_user_id, author_kind, body, idempotency_key)
  values (p_ticket_id, v_company_id, v_uid, 'buyer', v_body, v_key)
  returning id into v_new;
  return query select v_new, false;
end;
$$;

-- ---------------------------------------------------------------------------
-- Privileges: buyer RPCs -> authenticated + service_role only; internal helpers
-- and expiry maintenance are not buyer-callable.
-- ---------------------------------------------------------------------------
revoke all on function public.buyer_notifications_v1(integer, timestamptz) from public, anon;
revoke all on function public.mark_buyer_notification_read_v1(uuid) from public, anon;
revoke all on function public.customer_order_draft_expiry_v1() from public, anon;
revoke all on function public.customer_order_dispatch_instructions_v1() from public, anon;
revoke all on function public.buyer_support_messages_v1(uuid) from public, anon;
revoke all on function public.buyer_support_post_message_v1(uuid, text, text) from public, anon;
revoke all on function public.submit_customer_order_quoted_v1(text, text, date) from public, anon;
revoke all on function public.submit_customer_order_quoted_with_instructions_v1(text, text, date, text) from public, anon;
revoke all on function public.customer_checkout_quote_v1() from public, anon;
revoke all on function public.get_customer_order_draft_v1() from public, anon;
revoke all on function public.customer_order_status_v1() from public, anon;
revoke all on function public.customer_checkout_quote_ttl_v1() from public, anon, authenticated;
revoke all on function public.customer_draft_ttl_v1() from public, anon, authenticated;
revoke all on function public.customer_draft_last_activity_v1(uuid) from public, anon, authenticated;
revoke all on function public.customer_expire_stale_company_drafts_v1(uuid) from public, anon, authenticated;
revoke all on function public.customer_expire_stale_drafts_v1() from public, anon, authenticated;

grant execute on function public.buyer_notifications_v1(integer, timestamptz) to authenticated, service_role;
grant execute on function public.mark_buyer_notification_read_v1(uuid) to authenticated, service_role;
grant execute on function public.customer_order_draft_expiry_v1() to authenticated, service_role;
grant execute on function public.customer_order_dispatch_instructions_v1() to authenticated, service_role;
grant execute on function public.buyer_support_messages_v1(uuid) to authenticated, service_role;
grant execute on function public.buyer_support_post_message_v1(uuid, text, text) to authenticated, service_role;
grant execute on function public.submit_customer_order_quoted_v1(text, text, date) to authenticated, service_role;
grant execute on function public.submit_customer_order_quoted_with_instructions_v1(text, text, date, text) to authenticated, service_role;
grant execute on function public.customer_checkout_quote_v1() to authenticated, service_role;
grant execute on function public.get_customer_order_draft_v1() to authenticated, service_role;
grant execute on function public.customer_order_status_v1() to authenticated, service_role;
grant execute on function public.customer_expire_stale_drafts_v1() to service_role;

commit;
