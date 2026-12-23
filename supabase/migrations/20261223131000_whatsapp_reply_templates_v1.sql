-- Approved WhatsApp templates that staff may send once the 24-hour window has closed.
-- Core accepts a template reply only when it is listed here, and stores the approved
-- wording, so the inbox shows what the customer actually received.
-- The list starts empty: add a template with a forward migration after WhatsApp approves it.
-- Contract coverage: supabase/tests/20261223131000_whatsapp_reply_templates_v1.sql
-- rollback-plan: forward migration dropping the trigger, its function and the table.
begin;

create table public.whatsapp_reply_templates (
  template_name text not null check (template_name ~ '^[a-z][a-z0-9_]{1,63}$'),
  language_code text not null check (language_code ~ '^[a-z]{2,3}(_[A-Z]{2})?$'),
  label text not null check (length(btrim(label)) between 3 and 80),
  -- The sender passes no parameters, so a template with placeholders would be rejected.
  body_text text not null check (length(btrim(body_text)) between 1 and 1024 and position('{{' in body_text) = 0),
  approval_reference text not null check (length(btrim(approval_reference)) between 3 and 200),
  is_active boolean not null default true,
  created_at timestamptz not null default statement_timestamp(),
  primary key (template_name, language_code)
);

alter table public.whatsapp_reply_templates enable row level security;
revoke all on table public.whatsapp_reply_templates from public, anon, authenticated, service_role;
grant select on table public.whatsapp_reply_templates to authenticated;
create policy whatsapp_reply_templates_read
  on public.whatsapp_reply_templates for select to authenticated
  using (public.has_whatsapp_permission('wa.intake.read'));

create function public.guard_whatsapp_reply_template()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, public, pg_temp
as $$
declare
  v_body text;
begin
  -- An idempotent replay returns the existing row and never sends again.
  if exists (
    select 1 from public.whatsapp_operator_reply_outbox r
    where r.packet_id = new.packet_id and r.idempotency_key = new.idempotency_key
  ) then
    return new;
  end if;
  select t.body_text into v_body
  from public.whatsapp_reply_templates t
  where t.template_name = new.template_name and t.language_code = new.template_language and t.is_active;
  if v_body is null then
    raise exception 'WA_TEMPLATE_NOT_APPROVED' using errcode = 'P0001';
  end if;
  new.message_body := v_body;
  return new;
end;
$$;
revoke all on function public.guard_whatsapp_reply_template() from public, anon, authenticated, service_role;

-- Triggers run in name order. This one must run before wa6_operator_reply_disclosure,
-- so that the disclosure rule reads the wording that will be sent.
create trigger wa5_reply_template
  before insert on public.whatsapp_operator_reply_outbox
  for each row when (new.message_type = 'TEMPLATE')
  execute function public.guard_whatsapp_reply_template();

comment on table public.whatsapp_reply_templates is
  'WhatsApp-approved templates staff may send. Written only by migrations.';

commit;
