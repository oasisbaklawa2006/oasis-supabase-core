# Task 07a — `customer-document-artifacts-producer` (Core Edge, repository-only)

**Status:** CANDIDATE on branch `cursor/customer-document-artifacts-producer-0f7b`. **Not deployed** to Production or preview unless a separate owner-gated release is approved.

## Responsibility

Service-role-only Edge Function that:

1. Accepts `document_id` + `document_type` (`FINAL_INVOICE` | `PROFORMA_INVOICE`).
2. Re-reads canonical issued document facts and company ownership from Core; rejects non-`ISSUED` records.
3. Renders frozen invoice facts to `application/pdf`; enforces `%PDF-` header and **1 byte–20 MiB** (Buyer #153 alignment; minimum is not 1 MiB).
4. Uploads with `upsert: false` to:
   - `final-invoices/<company_id>/<invoice_id>.pdf`
   - `proforma-invoices/<company_id>/<proforma_id>.pdf`
   (Flat customer paths; ledger generators keep `{company_id}/{invoice_id}/{filename}` subfolders.)
5. Verifies upload via download + byte validation; inserts `customer_document_artifacts` with idempotent retry on unique conflicts; recovers orphan storage objects missing a row; retains the uploaded object if post-upload verification fails and attempts recovery on a later request; never deletes it on uncertain insert errors.

## Auth

- `verify_jwt = true` in `supabase/config.toml`.
- In-body `trustedServiceRoleAuthorization` — same contract as `whatsapp-packet-ai-worker` (service_role JWT role claim only; no anon/authenticated/finance paths).

## Storage policy audit

pgTAP `supabase/tests/20261222103000_customer_document_artifacts_producer_storage_audit_v1.sql` pins:

- Single authenticated SELECT path: `customer_document_read_owner_v1` → `customer_document_object_readable_v1`.
- No other authenticated policy references `final-invoices` / `proforma-invoices` without that predicate.
- Voided / non-issued documents remain denied via `customer_document_download_grant_url_v1` (also covered in #736 fixtures).

## Explicit non-goals

- No Production deploy, migration apply, or Storage mutation in this PR.
- Does not modify #742 (`product_media_484` S3), #534, or Buyer/Central repos.