# WhatsApp webhook: v196 baseline

Status: **candidate**. This change moves the protected release workflow to the current production baseline and adds the
matching rollback workflow. Merging it deploys nothing.

## Why the pin moved

The release workflow still expected v179. Governed release run `47851132527` (7 Dec 2026, release SHA
`084c82cd66332ebe3713598889676d7cdf802ce6`) replaced v179, so the preflight now stops at the live-baseline check.

| | Value | Source |
| --- | --- | --- |
| Live version | 196 | Supabase function list, read-only, 23 Dec 2026 |
| Live bundle (ezbr SHA-256) | `086c494e2a43cb1c6b7ddf7027b7ee9ae7221dc40eec65c4adbd5891d270f195` | same |
| Last deployed | 7 Dec 2026, 15:44 UTC | same, `updated_at` |

## Version numbers rise without a deployment

The 7 Dec release was published as v180 (see `WHATSAPP_CLICK2API_RECEIPT_FENCE_CUTOVER.md`). Production now reports
v196 with the same bundle hash and the same `updated_at`. `whatsapp-operator-reply-consumer` moved from v9 to v25 over the
same period, also with an unchanged bundle and `updated_at`. The cause was not confirmed; project-wide changes such as
editing Edge Function secrets are the likely one.

An exact version pin would therefore go stale again before a release. The workflow now requires:

- the exact reviewed bundle hash, unchanged and still checked at every step;
- a live version of at least 196;
- a deployed version higher than the one read immediately before deployment, instead of higher than the pin.

The release attestation records the version read immediately before deployment as `previousVersion`. The WA461
certification controller accepts that value with the same bundle hash.

`PREDEPLOY_VERSION` in the rollback package remains the reviewed baseline, 196, because the rollback workflow matches it.

## Database prerequisite

Production Migration Release run `51333159868` (release SHA `ec80358934c8be41c7e9843adafbf3afe1389f48`) is the latest
successful run. It replaces run `47303683729`. Its deployment artifact expires on 23 Mar 2027.

## Rollback

`.github/workflows/whatsapp-webhook-production-rollback-v196.yml` restores only the live source captured by the forward
release. The v179 and older rollback workflows are unchanged.

## Release sequence

1. Merge after independent review.
2. Run the release workflow with `deploy=false` from the current `main` SHA and require success.
3. Deploy with `deploy=true` and the protected `supabase-production` approval.
4. If the live bundle hash differs from the pin, stop. Another deployment has happened and needs its own review.

The operator-reply consumer release workflow still pins v8. It needs its own review before that function is next released.
