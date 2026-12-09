-- Core owns the ledger used by the Trace submit-central-scan service.
create table if not exists public.ols_central_scan_submissions (
  id uuid primary key default gen_random_uuid(),
  scan_history_id uuid,
  idempotency_key text not null,
  payload jsonb not null default '{}'::jsonb,
  status text not null default 'ready_to_submit'
    check (status in ('ready_to_submit','submitted','failed','retry_pending')),
  central_reference text,
  failure_reason text,
  submitted_at timestamptz,
  created_by uuid,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create unique index if not exists ols_central_scan_submissions_idempotency_uniq
  on public.ols_central_scan_submissions (idempotency_key);
create index if not exists ols_central_scan_submissions_status_idx
  on public.ols_central_scan_submissions (status);

create or replace function public.ols_scan_submission_touch_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at := pg_catalog.now();
  return new;
end;
$$;
revoke all on function public.ols_scan_submission_touch_updated_at()
  from public, anon, authenticated;

drop trigger if exists set_updated_at on public.ols_central_scan_submissions;
create trigger set_updated_at
  before update on public.ols_central_scan_submissions
  for each row execute function public.ols_scan_submission_touch_updated_at();

alter table public.ols_central_scan_submissions enable row level security;
drop policy if exists "ols_auth_read" on public.ols_central_scan_submissions;
drop policy if exists "ols_auth_write" on public.ols_central_scan_submissions;
drop policy if exists "ols_auth_update" on public.ols_central_scan_submissions;
revoke all on public.ols_central_scan_submissions from public, anon, authenticated;
grant select, insert, update on public.ols_central_scan_submissions to service_role;

-- Preserve historical rows for reconciliation while enforcing real receipts
-- on every new or updated row.
alter table public.ols_central_scan_submissions
  drop constraint if exists ols_central_scan_submissions_receipt_check;
alter table public.ols_central_scan_submissions
  add constraint ols_central_scan_submissions_receipt_check
  check (status <> 'submitted' or (
    submitted_at is not null
    and nullif(regexp_replace(replace(central_reference, chr(160), ' '),
      '^[[:space:]]+|[[:space:]]+$', '', 'g'), '') is not null
    and replace(central_reference, chr(160), ' ') !~* '^[[:space:]]*dry[[:space:]_-]*run'
  )) not valid;
