# WhatsApp webhook and operator-reply consumer: v179 / v8 baseline release train

Status: **candidate**. This change only advances the pinned production baselines of the two protected release workflows
and adds the matching rollback lane. It deploys nothing. Production is not modified by merging it.

## Why the pins moved

The webhook release workflow pinned `EXPECTED_LIVE_VERSION: "175"`. The governed release run `43579273087`
(14 Nov 2026, release SHA `61040b8a42b879300d0fae8c3b451eed85cc44d0`) deployed that train, so production is now
`whatsapp-webhook` **v179**. The consumer workflow pinned version `5`; production is `whatsapp-operator-reply-consumer`
**v8**. With stale pins both preflights fail by design (runs `47325411942` and `47325416894`, 4 Dec 2026) and the
deploy jobs are skipped. This is the correct fail-closed behaviour; the fix is a reviewed pin advance.

| Function | Live version | Live bundle (ezbr SHA-256) | Source of the pin |
| --- | --- | --- | --- |
| `whatsapp-webhook` | 179 | `90016f4bece97aa664acfa6976bf61e2d626120352385be4d6a38c0fe20a63bf` | Supabase Management API, read-only, 4 Dec 2026 |
| `whatsapp-operator-reply-consumer` | 8 | `e67d10830738a3f75ba5c63703e6b1fa3e47a8917e0e0dd4d64b946193778f79` | Supabase Management API, read-only, 4 Dec 2026 |

## Database prerequisite (webhook)

Both functions now call objects added by migration `20261203090000_whatsapp_click2api_receipt_correlation.sql`
(send-start fence, correlated status persistence, receipt provenance). It is applied in production by Production
Migration Release run **`47303683729`** (release SHA `99124a5d5175a7acc9658317bf0c3e3f5f88d004`, deployment job
`144944338174`, artifact `production-migration-deployment-99124a5d5175a7acc9658317bf0c3e3f5f88d004`). The webhook workflow's
prerequisite check requires that run to be completed, successful, bound to that SHA, and to still hold an unexpired artifact.

## Rollback lane

- The forward release captures the live v179 source before deploying it as `whatsapp-webhook-predeploy-v179.tar.gz`
  with a source manifest and closure hash.
- `.github/workflows/whatsapp-webhook-production-rollback-v179.yml` restores **only** that captured source, under the
  protected production environment, after revalidating the forward run, the artifact and the exact live state.
  `ROLLBACK_TO_VERSION: "179"`, `ROLLBACK_TO_BUNDLE_SHA` is the v179 bundle above.
- The v175 rollback lane and older lanes are historical and unchanged.
- The consumer has **no dedicated rollback workflow**. Its preflight captures `live-v8-function-recovery.tar.gz` plus a hash;
  restoring it is a manual, owner-approved protected redeploy. Pausing `pg_cron` job 10 is the immediate containment.

## Release sequence for this train

1. Merge this change after independent review.
2. Keep `pg_cron` job 10 `whatsapp-operator-reply-consumer-minute` paused until both functions are deployed and verified
   (an old consumer does not call the send fence).
3. Dispatch the preflight for each workflow (`deploy=false`) from the new `main` SHA and require success.
4. Deploy the webhook (`deploy=true`, protected `supabase-production` approval), then the consumer.
5. Verify live versions and bundles, then resume job 10 and confirm the queue drains without a re-send.
6. Observe the first real post-change Click2API callback read-only before any stricter `queue_id` validation.

## Invariants (unchanged)

- `https://crm.click2api.in/api/v1/messages` is the sole send endpoint.
- The 87 historical failed/quarantined outbox rows (17 `FAILED_FINAL`, 70 `QUARANTINED`) are never backfilled, replayed or rewritten.
- `AI-copy v46`, `OPENAI_API_KEY`, `VITE_MEDIA_PROMOTION_ENABLED` and the `catalogue-media-promote` preview-replay blocker stay held.
