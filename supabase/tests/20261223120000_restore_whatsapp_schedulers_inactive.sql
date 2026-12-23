-- Contract coverage for 20261223120000_restore_whatsapp_schedulers_inactive.sql.
-- A clean replay already holds these jobs from the original scheduler
-- migrations, so this asserts the substrate and the exact job definitions.
begin;
select plan(5);

select has_extension('pg_cron', 'pg_cron is installed');
select has_extension('pg_net', 'pg_net is installed');

select results_eq(
  $$select schedule, command from cron.job where jobname = 'whatsapp-zero-loss-hourly'$$,
  $$values ('7 * * * *'::text, 'select public.whatsapp_run_scheduled_reconciliation();'::text)$$,
  'exactly one reconciliation job with the original schedule'
);

select results_eq(
  $$select schedule, command from cron.job where jobname = 'whatsapp-packet-ai-consumer-minute'$$,
  $$values ('* * * * *'::text, 'select public.whatsapp_run_packet_ai_consumer_tick();'::text)$$,
  'exactly one packet AI consumer job with the original schedule'
);

select results_eq(
  $$select schedule, command from cron.job where jobname = 'whatsapp-operator-reply-consumer-minute'$$,
  $$values ('* * * * *'::text, 'select public.whatsapp_run_operator_reply_consumer_tick();'::text)$$,
  'exactly one operator reply consumer job with the original schedule'
);

select * from finish();
rollback;
