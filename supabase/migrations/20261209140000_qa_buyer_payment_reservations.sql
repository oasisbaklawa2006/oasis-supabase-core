create table if not exists public.qa_buyer_payment_sessions (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null,
  order_id uuid not null unique references public.orders(id),
  idempotency_key text not null,
  quote_fingerprint text not null,
  amount_minor bigint not null check (amount_minor > 0),
  expires_at timestamptz not null,
  provider_session_id text,
  provider_payment_id text unique,
  sandbox_paid_at timestamptz,
  unique (company_id, idempotency_key)
);
alter table public.qa_buyer_payment_sessions enable row level security;
revoke all on public.qa_buyer_payment_sessions from public, anon, authenticated, service_role;
grant select on public.qa_buyer_payment_sessions to service_role;
grant update (provider_session_id) on public.qa_buyer_payment_sessions to service_role;

create or replace function public.reserve_qa_buyer_payment_v1(
  p_company_id uuid, p_order_id uuid, p_key text, p_fingerprint text
)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_order public.orders;
  v_draft_id uuid;
  v_quote jsonb;
  v_expiry timestamptz;
  v_session public.qa_buyer_payment_sessions;
begin
  if p_key is null or p_key !~ '^[A-Za-z0-9._-]{16,128}$'
    or p_fingerprint is null or p_fingerprint !~ '^[a-f0-9]{32}$' then
    raise exception 'PAYMENT_INPUT_INVALID' using errcode = '22023';
  end if;

  select * into v_order from public.orders o
    where o.id = p_order_id and o.company_id = p_company_id and o.order_origin = 'CUSTOMER_APP'
    for update;
  if not found or coalesce(v_order.payment_status,'') not in ('unpaid','pending','awaiting_receipt')
      or coalesce(v_order.status,'') not in ('submitted','awaiting_advance','awaiting_payment') then
    raise exception 'PAYMENT_ORDER_FORBIDDEN' using errcode = '42501';
  end if;
  select d.id into strict v_draft_id from public.customer_order_drafts d
    where d.promoted_order_id = v_order.id and d.company_id = p_company_id;
  v_quote := jsonb_build_object('draft_id', v_draft_id,
    'lines', (select coalesce(jsonb_agg(s.line order by (s.line->>'product_id')::uuid), '[]'::jsonb)
      from jsonb_array_elements(v_order.checkout_snapshot) as s(line)),
    'sales_order_value', v_order.sales_order_value, 'advance_required', v_order.advance_required);
  if md5(v_quote::text) is distinct from p_fingerprint
    or v_order.advance_required is null or v_order.advance_required <= 0
    or v_order.advance_required * 100 <> trunc(v_order.advance_required * 100)
    or v_order.advance_required * 100 > 9007199254740991
    or jsonb_array_length(v_quote->'lines') = 0
    or exists (select 1 from jsonb_array_elements(v_quote->'lines') s(line)
      where s.line->>'currency' is distinct from 'INR') then
    raise exception 'PAYMENT_QUOTE_CHANGED' using errcode = '22023';
  end if;
  select q.expires_at into v_expiry from public.customer_checkout_quote_issues q
    where q.company_id = p_company_id and q.draft_id = v_draft_id and q.fingerprint = p_fingerprint
      and q.expires_at <= q.issued_at + public.customer_checkout_quote_ttl_v1()
    for share;
  if v_expiry is null or v_expiry <= clock_timestamp() then
    raise exception 'PAYMENT_QUOTE_EXPIRED' using errcode = '22023';
  end if;

  select * into v_session from public.qa_buyer_payment_sessions s where s.order_id = p_order_id;
  if found then
    if v_session.idempotency_key <> p_key or v_session.quote_fingerprint <> p_fingerprint
      or v_session.expires_at <= clock_timestamp()
      or v_session.sandbox_paid_at is not null then
      raise exception 'PAYMENT_RESERVATION_CONFLICT' using errcode = '23505';
    end if;
    return to_jsonb(v_session) || jsonb_build_object('created', false);
  end if;
  insert into public.qa_buyer_payment_sessions (company_id,order_id,idempotency_key,quote_fingerprint,amount_minor,expires_at)
    values (p_company_id,p_order_id,p_key,p_fingerprint,(v_order.advance_required * 100)::bigint,v_expiry)
    returning * into v_session;
  return to_jsonb(v_session) || jsonb_build_object('created', true);
end;
$$;

create or replace function public.reconcile_qa_buyer_payment_v1(
  p_session_id uuid, p_amount_minor bigint, p_provider_payment_id text
)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_session public.qa_buyer_payment_sessions;
begin
  select * into v_session from public.qa_buyer_payment_sessions s where s.id = p_session_id for update;
  if not found or v_session.amount_minor is distinct from p_amount_minor
    or coalesce(p_provider_payment_id, '') !~ '^[A-Za-z0-9_-]{1,128}$' then
    raise exception 'PAYMENT_RECEIPT_MISMATCH' using errcode = '22023';
  end if;
  if v_session.provider_payment_id is not null then
    if v_session.provider_payment_id <> p_provider_payment_id then
      raise exception 'PAYMENT_RECEIPT_CONFLICT' using errcode = '23505';
    end if;
    return;
  end if;
  -- Reconcile sandbox evidence only. This path cannot change order or retail payment state.
  update public.qa_buyer_payment_sessions s set provider_payment_id = p_provider_payment_id,
    sandbox_paid_at = clock_timestamp() where s.id = p_session_id;
end;
$$;
revoke all on function public.reserve_qa_buyer_payment_v1(uuid, uuid, text, text) from public, anon, authenticated;
revoke all on function public.reconcile_qa_buyer_payment_v1(uuid, bigint, text) from public, anon, authenticated;
grant execute on function public.reserve_qa_buyer_payment_v1(uuid, uuid, text, text) to service_role;
grant execute on function public.reconcile_qa_buyer_payment_v1(uuid, bigint, text) to service_role;

-- The Edge verifies the bearer with Auth and calls this using that same bearer.
create or replace function public.qa_buyer_payment_company_v1()
returns uuid language sql security definer set search_path = '' as $$
  select case when auth.uid() is not null then public.customer_buyer_eligible_company_id() end;
$$;
revoke all on function public.qa_buyer_payment_company_v1() from public, anon, authenticated;
grant execute on function public.qa_buyer_payment_company_v1() to authenticated;
