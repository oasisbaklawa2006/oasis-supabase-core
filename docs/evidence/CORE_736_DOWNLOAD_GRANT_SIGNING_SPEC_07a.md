# 07a — `customer_documents_v1().download_grant_url`: signing / granting follow-up (spec notes)

**Status:** SPEC ONLY. No migration or Edge function is created by this document. Basis: Core `main` `f40ec0f` (#736).

## What #736 shipped (facts)

- `customer_documents_v1()` returns a trailing `download_grant_url text`, authenticated-only.
- The value is `/storage/v1/object/authenticated/<bucket>/<path>` — a **route**, not a signed URL. A client must fetch it with the buyer's own JWT in the `Authorization` header; it is not a shareable link.
- Source of truth: `public.customer_document_artifacts` (RLS on; `service_role` SELECT/INSERT only; buckets limited to `final-invoices` / `proforma-invoices`; traversal-safe `object_path`; append-only for `service_role`).
- Access is enforced twice: the internal helper `customer_document_download_grant_url_v1` (no client EXECUTE; issued, owned, matching documents only) and storage policy `customer_document_read_owner_v1` via the SECURITY DEFINER predicate `customer_document_object_readable_v1`.
- `final_invoices.document_reference` is deliberately **not** used.

## Why NULL is expected today

Both buckets are empty and **no producer writes `customer_document_artifacts`**. Every row therefore returns `download_grant_url = NULL`. NULL is correct fail-closed behaviour, not a defect.

## To make the grant real (not done; each item needs owner sign-off)

1. **Producer (service-role):** whichever Finance/Core job renders the invoice PDF uploads it to `final-invoices/<company_id>/<invoice_number>.pdf` and inserts the matching `customer_document_artifacts` row (one row per issued document). Must not run for VOIDED/unissued documents. No such job exists today.
2. **Signing decision (owner):**
   - Option A (current): keep the authenticated route. Buyer fetches with its JWT; no expiry; revoked immediately if the document is voided or eligibility changes.
   - Option B: a Core Edge function mints `createSignedUrl(path, 300)` after re-checking eligibility through `customer_documents_v1`. Adds an Edge surface (needs the Edge governance, `verify_jwt=true`, and Preview), and a URL that survives revocation for up to its TTL.
   Recommendation: A until a Buyer UX need for shareable/expiring links is stated.
3. **Pins:** the earlier pgTAP pin "no storage paths in the contract" was narrowed in #736; any wider exposure (e.g. returning bucket/path columns) needs a new explicit decision.

## Closing Buyer invoice UAT — conditions

Do not close Buyer invoice UAT on the strength of #736 merging. Closure requires: (a) the producer in item 1 is built and signed off, (b) one real issued invoice has an artifact row and the Buyer downloads it with its own JWT, (c) a second company's buyer is denied, (d) a voided document yields NULL, (e) the release has been applied to Production. Until then the Buyer UI must treat NULL as "no download available". **PR MERGED != STAGE CLEARED.**
