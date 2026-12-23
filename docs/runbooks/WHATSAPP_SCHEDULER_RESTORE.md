# Restoring the WhatsApp schedulers

Status: PLAN ONLY. Nothing here has been executed against production. Each numbered
production step needs explicit owner approval.

## What happened

On 2026-12-21 at 19:05:25 UTC (2026-12-22 00:35:25 IST) `DROP EXTENSION` for `pg_cron`
and `pg_net` was run from the production dashboard. It was not intended. `pgtap` was
created in production at 19:06:17 UTC by the same dashboard session. Data statements are
not written to the database log, so the full script must be reviewed.

Three jobs stopped: `whatsapp-zero-loss-hourly`, `whatsapp-packet-ai-consumer-minute`
and `whatsapp-operator-reply-consumer-minute`.

## Before release

1. Review the full dashboard script for any other change.
2. Re-run the read-only checks. Counts below were taken on 2026-12-23 and will move.

```sql
select status, count(*) from public.whatsapp_operator_reply_outbox
where status in ('QUEUED', 'FAILED_RETRYABLE', 'SENDING') group by 1;          -- was: none
select id, state, created_at from public.whatsapp_packet_ai_dispatch_jobs
where state not in ('COMPLETED', 'DEAD_LETTERED');                            -- was: 1 QUEUED
select status, count(*) from public.notification_outbox
where status not in ('sent', 'quarantined') group by 1;                       -- was: none
```

3. A person answers the messages received since the stop. Outside the 24-hour window,
   use an approved template.
4. Set each old packet AI job aside so it cannot trigger a late automatic reply, using
   `dead_letter_whatsapp_packet_ai_dispatch_job`. The call is described in
   `WHATSAPP_HISTORICAL_DISPATCH_JOB_RECOVERY.md`. Confirm it returned `true`: it returns
   `false` for a job it cannot take, and then nothing has changed.

## Release

Release `20261223120000_restore_whatsapp_schedulers_inactive.sql` through the protected
production migration workflow. The release applies every pending migration on the chosen
commit, so review that list first. The three jobs are created with `active = false`.

```sql
select jobname, schedule, active from cron.job order by 1;   -- 3 rows, all false
```

## Switch on, one at a time

Order: reconciliation, then the packet AI consumer, then the operator reply consumer.
Check the job's runs before switching on the next one.

New messages keep queueing while the jobs are off, so repeat the checks just before
each consumer is switched on:

- Packet AI: run the step 2 packet AI query. Answer any message still waiting, then set
  aside every listed job as in step 4. Switch on only when the query returns no rows.
- Operator reply: run the step 2 outbox query. Switch on only when it returns no rows.
  There is no set-aside procedure for these rows; if any are listed, stop and ask the owner.

```sql
select cron.alter_job((select jobid from cron.job where jobname = '<name>'), active := true);

select j.jobname, d.status, d.return_message, d.start_time
from cron.job_run_details d join cron.job j using (jobid)
order by d.start_time desc limit 10;
```

A `succeeded` run only shows that the database submitted the request. Also check the edge
function logs for HTTP 200, send one test message, and watch for 24 hours. An earlier
audit reports the packet AI worker rejecting calls from the message stitcher with 401;
that cause is unconfirmed and is not fixed by this migration.

## Stop

```sql
select cron.alter_job((select jobid from cron.job where jobname = '<name>'), active := false);
```

## Afterwards

Remove `pgtap` from production and limit who can run SQL from the dashboard.
