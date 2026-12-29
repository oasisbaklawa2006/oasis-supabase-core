-- Spending authority for AI clean-up of real product photos in AI Studio.
--
-- The product-photo-ai Edge function sends one real photo and an allowed clean-up (light, background, noise, colour
-- cast, exposure) to the image model, and returns the result to the person who asked. It saves nothing: a person
-- compares both photos and submits the result through the existing private staging and media review.
--
-- One request holds its worst-case cost before the provider is called and is then charged for verified usage. Anything
-- unclear keeps the full hold. Limits are CHECK-bounded, so raising one, or switching this on, takes a reviewed migration.
-- Prices are Google's published ones for gemini-nano-banana-3 (24 December 2026). Every output token is charged at the
-- image price, so thinking tokens are over-counted, never under-counted.
--
-- OFF by default. This migration spends nothing.

begin;

create table public.product_photo_ai_policy_v1 (
  singleton boolean primary key default true check (singleton),
  enabled boolean not null default false,
  disabled_reason text,
  model text not null,
  input_micro_usd_per_million_tokens integer not null check (input_micro_usd_per_million_tokens > 0),
  output_micro_usd_per_million_tokens integer not null check (output_micro_usd_per_million_tokens > 0),
  max_input_tokens integer not null check (max_input_tokens between 1 and 4000),
  max_output_tokens integer not null check (max_output_tokens between 1 and 4096),
  per_user_minute_requests integer not null check (per_user_minute_requests between 1 and 3),
  per_user_day_requests integer not null check (per_user_day_requests between 1 and 20),
  company_day_micro_usd integer not null check (company_day_micro_usd between 1 and 5000000),
  company_month_micro_usd integer not null check (company_month_micro_usd between 1 and 25000000)
);
insert into public.product_photo_ai_policy_v1 (
  model, input_micro_usd_per_million_tokens, output_micro_usd_per_million_tokens, max_input_tokens, max_output_tokens,
  per_user_minute_requests, per_user_day_requests, company_day_micro_usd, company_month_micro_usd
) values ('gemini-nano-banana-3', 1500000, 30000000, 4000, 4096, 3, 20, 5000000, 25000000);

create table public.product_photo_ai_requests_v1 (
  id uuid primary key default gen_random_uuid(),
  actor_id uuid not null,
  product_id uuid not null,
  operations text[] not null,
  source_sha256 text not null,
  output_sha256 text,
  model text not null,
  status text not null default 'reserved' check (status in ('reserved', 'settled', 'held')),
  reserved_micro_usd integer not null check (reserved_micro_usd > 0),
  charged_micro_usd integer check (charged_micro_usd >= 0),
  input_tokens integer,
  output_tokens integer,
  provider_response_id text,
  created_at timestamptz not null default now(),
  settled_at timestamptz
);
create index product_photo_ai_requests_created_idx on public.product_photo_ai_requests_v1 (created_at);
comment on table public.product_photo_ai_requests_v1 is
  'One row per paid photo request. reserved and held rows count at the full hold, settled rows at the verified charge.';

alter table public.product_photo_ai_policy_v1 enable row level security;
alter table public.product_photo_ai_requests_v1 enable row level security;
revoke all on public.product_photo_ai_policy_v1, public.product_photo_ai_requests_v1 from public, anon, authenticated, service_role;

create function public.reserve_product_photo_ai_v1(p_actor uuid, p_product uuid, p_operations text[], p_source_sha256 text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_policy public.product_photo_ai_policy_v1%rowtype;
  v_hold integer;
  v_day timestamptz := date_trunc('day', now() at time zone 'UTC') at time zone 'UTC';
  v_month timestamptz := date_trunc('month', now() at time zone 'UTC') at time zone 'UTC';
  v_user_minute integer;
  v_user_day integer;
  v_company_day bigint;
  v_company_month bigint;
  v_id uuid;
begin
  -- Every limit is read and used in one step, so two requests cannot both take the last of the budget.
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('product_photo_ai_v1', 0));
  select * into strict v_policy from public.product_photo_ai_policy_v1;
  if not v_policy.enabled then
    return jsonb_build_object('refused', 'disabled');
  end if;
  if not coalesce(public.is_internal_staff(p_actor), false) then
    return jsonb_build_object('refused', 'forbidden');
  end if;
  if coalesce(cardinality(p_operations), 0) = 0
    or not p_operations <@ array['lighting_balance', 'background_cleanup', 'noise_reduction', 'color_cast_correction', 'exposure_normalization']
    or coalesce(p_source_sha256, '') !~ '^[0-9a-f]{64}$'
    or not exists (select 1 from public.products p where p.id = p_product)
  then
    return jsonb_build_object('refused', 'invalid');
  end if;

  v_hold := ceil(v_policy.max_input_tokens * v_policy.input_micro_usd_per_million_tokens::numeric / 1000000)
    + ceil(v_policy.max_output_tokens * v_policy.output_micro_usd_per_million_tokens::numeric / 1000000);
  select count(*) filter (where r.actor_id = p_actor and r.created_at > now() - interval '1 minute'),
    count(*) filter (where r.actor_id = p_actor and r.created_at >= v_day),
    coalesce(sum(coalesce(r.charged_micro_usd, r.reserved_micro_usd)) filter (where r.created_at >= v_day), 0),
    coalesce(sum(coalesce(r.charged_micro_usd, r.reserved_micro_usd)) filter (where r.created_at >= v_month), 0)
  into v_user_minute, v_user_day, v_company_day, v_company_month
  from public.product_photo_ai_requests_v1 r
  where r.created_at >= least(v_month, now() - interval '1 minute');
  if v_user_minute >= v_policy.per_user_minute_requests or v_user_day >= v_policy.per_user_day_requests
    or v_company_day + v_hold > v_policy.company_day_micro_usd or v_company_month + v_hold > v_policy.company_month_micro_usd
  then
    return jsonb_build_object('refused', 'limit');
  end if;

  insert into public.product_photo_ai_requests_v1 (actor_id, product_id, operations, source_sha256, model, reserved_micro_usd)
  values (p_actor, p_product, p_operations, p_source_sha256, v_policy.model, v_hold)
  returning id into v_id;
  return jsonb_build_object('id', v_id, 'model', v_policy.model, 'max_output_tokens', v_policy.max_output_tokens);
end;
$$;

-- Call with null tokens when the provider's answer is missing or unclear.
create function public.settle_product_photo_ai_v1(
  p_id uuid, p_input_tokens integer, p_output_tokens integer, p_model text, p_output_sha256 text, p_provider_response_id text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_policy public.product_photo_ai_policy_v1%rowtype;
  v_request public.product_photo_ai_requests_v1%rowtype;
  v_charge bigint;
  v_violation text;
begin
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('product_photo_ai_v1', 0));
  select * into v_request from public.product_photo_ai_requests_v1 r where r.id = p_id;
  if not found then
    raise exception 'PHOTO_AI_REQUEST_NOT_FOUND' using errcode = 'P0002';
  end if;
  if v_request.status <> 'reserved' then
    return jsonb_build_object('status', v_request.status, 'charged_micro_usd', v_request.charged_micro_usd);
  end if;
  select * into strict v_policy from public.product_photo_ai_policy_v1;

  if p_model is not null and p_model <> v_request.model and not starts_with(p_model, v_request.model || '-') then
    v_violation := 'model_mismatch';
  end if;
  if v_violation is null and p_input_tokens between 0 and 1000000 and p_output_tokens between 0 and 1000000 and p_model is not null then
    v_charge := ceil(p_input_tokens::numeric * v_policy.input_micro_usd_per_million_tokens / 1000000)
      + ceil(p_output_tokens::numeric * v_policy.output_micro_usd_per_million_tokens / 1000000);
    if v_charge > v_request.reserved_micro_usd then
      v_violation := 'charge_above_hold';
    end if;
  end if;

  update public.product_photo_ai_requests_v1 r
  set status = case when v_charge is null then 'held' else 'settled' end,
    charged_micro_usd = coalesce(v_charge, r.reserved_micro_usd),
    input_tokens = p_input_tokens, output_tokens = p_output_tokens, output_sha256 = p_output_sha256,
    provider_response_id = left(p_provider_response_id, 200), settled_at = now()
  where r.id = p_id
  returning * into v_request;
  -- The assumptions behind the budget no longer hold, so stop spending until someone has looked.
  if v_violation is not null then
    update public.product_photo_ai_policy_v1 set enabled = false, disabled_reason = v_violation;
  end if;
  return jsonb_build_object('status', v_request.status, 'charged_micro_usd', v_request.charged_micro_usd, 'violation', v_violation);
end;
$$;

revoke all on function public.reserve_product_photo_ai_v1(uuid, uuid, text[], text) from public, anon, authenticated, service_role;
revoke all on function public.settle_product_photo_ai_v1(uuid, integer, integer, text, text, text) from public, anon, authenticated, service_role;
grant execute on function public.reserve_product_photo_ai_v1(uuid, uuid, text[], text) to service_role;
grant execute on function public.settle_product_photo_ai_v1(uuid, integer, integer, text, text, text) to service_role;

commit;
