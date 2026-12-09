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
