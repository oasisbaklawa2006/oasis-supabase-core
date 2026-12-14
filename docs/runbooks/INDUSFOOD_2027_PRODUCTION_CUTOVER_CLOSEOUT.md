# Indusfood 2027 Core production cutover — evidence and owner acceptance

Status: **OPEN — owner acceptance and outstanding evidence remain pending**. This records the observed state on 15 December 2026 (IST).

## Scope and source

- Production project `tcxvcatsqqertcnycuop`.
- Released Core commit `e0510918ba7eecc3757c4d0122e27536dba8deff`.
- [Phase A recovery 49334385605](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49334385605) succeeded. Its signed recovery certificate is artifact [16780922057](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49334385605/artifacts/16780922057). The described migration ledger advanced from 525 to 544. A current read-only ledger count returned 544 and latest version `20261214074500`.
- Phase A ran in `restricted_observer_catalog_only` mode. Its certificate did not establish row-level rollout flags or storage invariants. Direct read-only production SQL below separately checked those specific rows and bucket/object properties. This does not prove original object bytes or metadata remained unchanged beyond their recorded timestamps.

## Seven production release records

The bundle SHA-256 is the current Supabase Management API `ezbr_sha256`, observed during this closeout. Preflight artifact IDs identify the reviewed or same-run archive indicated. Rollback hashes are the inner tarball SHA-256, not the GitHub outer ZIP digest. Owner review is pending where noted.

| Function | Successful deployment | Version | Status | Gateway JWT | Current bundle SHA-256 | Approved preflight run / artifact | Deployment or final evidence artifact | Inner rollback SHA-256 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| catalogue-media-promote | [49360427945](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49360427945) | 1 | ACTIVE | true | `a2c81decb85ac669d209fe994e28f0ea85d8d02749a3b6e46721755c95a93f5e` | first deploy / [16795576336](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49360427945/artifacts/16795576336) | [16795571458](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49360427945/artifacts/16795571458) | First deploy, no prior function archive |
| catalogue-ai-copy | [49369382523](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49369382523) | 49 | ACTIVE | true | `141f5ce74ba12ddb7bc0434a2c6ac66fb7adbe9ba5d87e4866e2ced417781675` | 49361461849 / [16795402535](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49361461849/artifacts/16795402535) | [16799935085](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49369382523/artifacts/16799935085) | `571d083957d3a697fe59219919b760897380d25199e3112128da1a66d42b1e21` |
| ai-order-parse | [49382739137](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49382739137) | 10 | ACTIVE | true | `385e482779fc5a4afb0fb11669339af3e99c2a5572abb7acd30e44015b674bb6` | 49378862162 / [16801299750](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49378862162/artifacts/16801299750) | [16805457895](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49382739137/artifacts/16805457895) | `b539b9094623b4ac444f46c9bc80794e3547cc5fe7aebe16d4917a696a1b5335` |
| whatsapp-packet-ai-worker | [49371747969](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49371747969) | 25 | ACTIVE | true | `4d09ad1df6874cd4f8cec7aca625735c51da99372c2d92afc15717a05596dee1` | same run / [16799467214](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49371747969/artifacts/16799467214) | [16799952595](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49371747969/artifacts/16799952595) | `2f7dc00b1ee04f5872ae7172b099a979470bcdd9dfebfba538cb6ab04e4fd78f` |
| whatsapp-packet-ai-consumer | [49372788009](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49372788009) | 10 | ACTIVE | false | `f0eb2d130beb00973ea42fca4bf968c2ed6e223c20a3d8bb21fad41b9a3edca3` | same run / [16800916454](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49372788009/artifacts/16800916454) | [16801423728](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49372788009/artifacts/16801423728) | `12046a8f164d20091fb7a3305bd7f3749417fd07f53a2acce7053eb8ddc2daee` |
| submit-central-scan | [49384048439](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49384048439) | 41 | ACTIVE | true | `3bf2cbd9b3d2e70674a3835e5ab4679f6c3dc0c2a3f2ac09d9f93fec7f0e41d6` | 49381465020 / [16802758890](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49381465020/artifacts/16802758890) | [16803949119](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49384048439/artifacts/16803949119) | `301717e7fd2d20318e0b82e33e8301df01b844312336ea354def70bf878622c6` |
| whatsapp-content-interpret | [49384943007](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49384943007) | 23 | ACTIVE | true | `0ce248b7b5764ee20da602649ccbc93ff52bb2645b2ff12a45379bef4fa40b59` | 49381805570 / [16804542993](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49381805570/artifacts/16804542993) | [16806551181](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49384943007/artifacts/16806551181) | `ae62916afd7bb57464f179b620896d2296e0742f921cfeb312eb0f0f4008e7c3` |

Worker and consumer deployments used the preflight in the same dispatch. Their inner tarball hashes were calculated directly from the downloaded ZIP entries after each ZIP digest matched the GitHub artifact digest. Independent owner review remains pending. Consumer evidence artifact 16801423728 is the successful postverification certificate; provisional deployment evidence is [16799204913](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49372788009/artifacts/16799204913). The successful consumer observation recorded 15 consecutive healthy scheduler ticks with zero defects. The separately supplied 40/40 HTTP 200 claim has not been independently verified in this record.

### Negative probes

- `catalogue-media-promote`, `catalogue-ai-copy`, and `ai-order-parse` deployment jobs completed their anonymous and invalid-JWT rejection steps successfully. Refer to their respective linked job logs for the captured response bodies and codes.
- Worker deployment job [151946662275](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49371747969/job/151946662275) recorded unauthenticated POST 401 and invalid-JWT POST 401.
- Consumer has gateway `verify_jwt=false` by design. Its postverification job [151954702826](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49372788009/job/151954702826) recorded missing machine secret 401 and incorrect secret 403.
- Scan and Content Interpret deployment jobs completed gateway-specific anonymous and invalid-JWT denial checks, requiring 401, and verified active version, JWT configuration, deployed source closure and signed provenance. [Scan job](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49384048439/job/151990792118) · [Interpret job](https://github.com/oasisbaklawa2006/oasis-supabase-core/actions/runs/49384943007/job/151993882239).
- Do not infer a live authenticated scan or confirmed WA-18 ingestion from those negative checks. The transport remains held pending separate commissioning.

## Read-only production database checks

Observed 15 December 2026 (IST), using production catalog and read-only SELECT queries. No target function was executed.

- `trace_scan_claim_v2` grants EXECUTE to `service_role`, with no PUBLIC, anon or authenticated EXECUTE. The inspected v1 function body unconditionally raises `SCAN_CLAIM_PROTOCOL_UPGRADE_REQUIRED` with SQLSTATE `55000`. Its v1 compatibility denial was verified from the deployed definition without invoking it.
- `publish_company_commercial_policy_v1(uuid,bigint,text,boolean,text,text,text)` is executable by authenticated, with no PUBLIC, anon or service-role EXECUTE. The postgres owner retains owner privileges. Both commercial-policy and credit-exposure singleton rollout tables contain one row with `enabled=false`.
- All 18 named OA-FIN-PAY-002 held mutator RPCs were present and none granted EXECUTE to anon, authenticated or service_role. Their PUBLIC grant was checked by the Phase A catalog certificate. See [the exact signature list](https://github.com/oasisbaklawa2006/oasis-supabase-core/blob/e0510918ba7eecc3757c4d0122e27536dba8deff/scripts/sql/verify-indusfood-phase-a-holds.sql).
- `product-media` matched the public bucket, 50 MiB limit and eight MIME-type contract. The query counted 56 original objects created before 2026-12-14T14:05:28Z and zero with an update timestamp at or after that cutoff. `offline-collection-proofs` had zero matching buckets. Later legitimate product-media additions do not invalidate this count.
- Live Triage Producer: no Edge function slug containing `triage` was listed and no pg_cron job name or command containing `triage` was found. These observations alone do not rule out an external producer. **Hold confirmation remains open.**
- 3PGS full-store aggregate hold: **not yet established**. The existing `b2b_3pgs_sales_satellite_stock_summary` view has authenticated SELECT and its definition aggregates `3PGS` balances for `SALES_EXECUTIVE`. Determine whether this scoped view is within the intended hold and identify the authoritative held aggregate before accepting it. Related satellite demand and packaging catalogue views exist.
- Owner attestation is required for absence of all `CENTRAL_SCAN_*` secrets and `AI_STUDIO_AI_ENABLED` not being `true`. These values have not been read or asserted here.

## Governance

- Owner reports temporary freeze ruleset `29482455` was deleted. The previously accessible rule URL now returned GitHub “Page not found” in the signed-in session. This observation supports removal but is not an independent audit-log deletion event. [Ruleset URL](https://github.com/oasisbaklawa2006/oasis-supabase-core/settings/rules/29482455).
- [Oasis-Trace PR #49](https://github.com/oasisbaklawa2006/oasis-trace/pull/49) is closed, unmerged, and its owner recorded [closure as superseded](https://github.com/oasisbaklawa2006/oasis-trace/pull/49#issuecomment-7713827547).

## Open closeout items

1. Establish and independently review the Live Triage Producer and 3PGS aggregate holds, accounting for the existing scoped stock summary.
2. Owner verify the two secret/configuration attestations below and sign. Confirm any other acceptance required by the governing cutover runbook.

## Owner acceptance

- [ ] I reviewed the [seven production release records](#seven-production-release-records), [negative probes](#negative-probes), [read-only production database checks](#read-only-production-database-checks), and [governance observations](#governance), including the remaining open items above.
- [ ] I attest that all `CENTRAL_SCAN_*` secrets are absent in production and `AI_STUDIO_AI_ENABLED` is not `true`.
- [ ] I accept the restricted-observer certificate limit and the direct read-only row-level checks described above.
- [ ] I accept the intended Live Triage Producer and 3PGS aggregate hold posture, with supporting evidence attached.

Owner: ____________________   Date/time (IST): ____________________  
Acceptance reference: ____________________
