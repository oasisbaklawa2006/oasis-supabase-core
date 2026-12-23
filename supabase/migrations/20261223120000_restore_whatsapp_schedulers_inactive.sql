-- Restore the scheduler substrate and the three WhatsApp jobs, switched OFF.
--
-- pg_cron and pg_net were dropped from the production dashboard on 2026-12-21
-- 19:05:25 UTC. The migrations that first installed them and scheduled the jobs
-- are already recorded as applied, so they cannot run again.
--
-- Jobs are created with active = false: applying this migration sends nothing.
-- Switching them on is a separate, owner-approved step:
-- docs/runbooks/WHATSAPP_SCHEDULER_RESTORE.md
--
-- A job that already exists is left exactly as it is.

begin;

create extension if not exists pg_cron with schema pg_catalog;
create extension if not exists pg_net with schema public;

do $$
declare
  v_job record;
  v_jobid bigint;
begin
  for v_job in
    select *
    from (values
      ('whatsapp-zero-loss-hourly', '7 * * * *',
       'select public.whatsapp_run_scheduled_reconciliation();'),
      ('whatsapp-packet-ai-consumer-minute', '* * * * *',
       'select public.whatsapp_run_packet_ai_consumer_tick();'),
      ('whatsapp-operator-reply-consumer-minute', '* * * * *',
       'select public.whatsapp_run_operator_reply_consumer_tick();')
    ) as jobs(jobname, schedule, command)
  loop
    if not exists (select 1 from cron.job j where j.jobname = v_job.jobname) then
      v_jobid := cron.schedule(v_job.jobname, v_job.schedule, v_job.command);
      perform cron.alter_job(v_jobid, active := false);
    end if;
  end loop;
end
$$;

commit;
