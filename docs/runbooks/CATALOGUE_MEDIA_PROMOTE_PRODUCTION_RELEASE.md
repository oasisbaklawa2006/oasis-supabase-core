# Catalogue media promote: protected first production release

Function: `catalogue-media-promote` (reviewer-gated promotion of private staged media, `product-media-staging` -> `product-media`, then approval).
Workflow: `.github/workflows/catalogue-media-promote-production-release.yml` (manual dispatch only).

## Order (each step is a separate human-approved action)

1. Core #643 merged (migrations `20261202091000`, `20261202092000` and the function source on `main`).
2. **Migrations released to Production** by `Production Migration Release`. Record that run's ID; the function release refuses to deploy without it.
3. **Preview exercise** (human-run on a recreated preview branch): real Storage copy, the public URL host the gateway reports equal to the host used for approval, two concurrent requests for one draft, claim lease expiry, and a failed removal that leaves the claim in `cleanup`. Evidence is attached to the release approval.
4. Set the Production Edge secret `AI_STUDIO_MEDIA_ALLOWED_ORIGIN` to the exact AI Studio origin (owner action; the workflow only checks the secret's *name*). Without it the function refuses every browser request (`origin_not_allowed`).
5. Dispatch with `deploy=false` (read-only preflight): verifies main, the migration evidence, and that the function does not yet exist.
6. Dispatch with `deploy=true`, `preview_exercise_approved=true`, `rollback_approved=true`, and `supabase-production` environment approval.
7. Human acceptance with a real reviewer JWT against one real staged draft.
8. Only then set `VITE_MEDIA_PROMOTION_ENABLED=true` for AI Studio (default off).

## Controls

- JWT verification stays on (`verify_jwt` is asserted `true`); the function is deliberately **not** declared in `supabase/config.toml` (16-function cap).
- Service credentials are used only for the Storage copy/removal, reading the draft, and the two server-only acknowledgements (`catalogue_media_promotion_copy_confirmed_v1`, `catalogue_media_promotion_cleanup_done_v1`, granted to `service_role` alone). Every claim, approval and release RPC runs as the calling reviewer.
- A claim left in `cleanup` blocks retries by design (operator review): query `catalogue_media_promotion_claims_v1` for rows in `claimed`/`cleanup` past `lease_expires_at`.

## Rollback

Nothing is live before the first release. Rollback is deleting the function (`supabase functions delete catalogue-media-promote --project-ref tcxvcatsqqertcnycuop`), performed by an owner outside this workflow, and setting `VITE_MEDIA_PROMOTION_ENABLED` back to off in AI Studio (redeploying it), so AI Studio stops calling the deleted function; leaving the flag off alone is not a rollback once it has been enabled. Promoted objects already approved remain valid public media.
