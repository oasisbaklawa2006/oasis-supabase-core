# Staff WhatsApp alerts: turning them on

Each step is a production change and needs the owner's approval.

1. Release migration `20261228100000_staff_alerts_v1.sql`.
2. Deploy `staff-alert-sender`. It sends nothing until step 5.
3. Enter staff numbers and duty hours (`set_staff_alert_recipient_v1`, admin session). With none, nothing is queued.
4. Confirm the approved templates `staff_new_message` and `staff_unclaimed_message` (language `en`, two body variables each).
5. Set function secret `STAFF_ALERTS_ENABLED=true`.
6. Schedule it every minute:

```sql
select cron.schedule('staff_alert_sender_v1', '* * * * *', $cron$
  select net.http_post(
    url := replace((select decrypted_secret from vault.decrypted_secrets where name = 'whatsapp_operator_reply_consumer_url_v1'),
      'whatsapp-operator-reply-consumer', 'staff-alert-sender'),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-oasis-worker-secret',
      (select decrypted_secret from vault.decrypted_secrets where name = 'whatsapp_operator_reply_consumer_v1')),
    body := '{}'::jsonb,
    timeout_milliseconds := 120000)
$cron$);
```

It reuses the operator-reply consumer's Vault secret and URL entries.

Stop: `select cron.unschedule('staff_alert_sender_v1');` or set `STAFF_ALERTS_ENABLED=false`.
