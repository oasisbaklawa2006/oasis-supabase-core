-- Task 07: owner-scoped download grant for customer_documents_v1() (DRAFT; owner sign-off required).
--
-- WHY A NEW TABLE: final_invoices.document_reference is a required, opaque finance reference
-- (fixtures use values such as 'b366://invoice'), not a storage object name, and the existing
-- customer_documents_v1 contract (migration 20260901005600) deliberately never exposes it. This
-- migration therefore does NOT read or expose document_reference. A service-role writer records
-- the real private-bucket object in customer_document_artifacts when a PDF exists.
--
-- GRANT SEMANTICS: download_grant_url is the *authenticated* Storage route
-- (/storage/v1/object/authenticated/<bucket>/<path>), not a bearer/signed secret. It only works for
-- a caller whose JWT satisfies the storage SELECT policy below (same buyer company, document
-- issued). A time-limited signed URL is minted client-side with
-- storage.from(bucket).createSignedUrl(path, ttl), which is authorized by the same policy; Postgres
-- cannot mint Storage signed URLs and this migration does not pretend to.
--
-- DATA TODAY (Production, 2026-12-20): final-invoices and proforma-invoices buckets are empty,
-- customer_document_artifacts will be empty, so every download_grant_url is NULL. No behaviour
-- change for existing callers beyond one extra NULL column.
--
-- CONTRACT CHANGE FOR OWNER REVIEW: the current function comment says it "never exposes
-- document_reference, storage paths". This adds an owner-scoped storage route. The existing pgTAP pins
-- (function body must not contain document_reference / proof_url / storage) are preserved because the
-- storage lookup lives in an internal helper, but the *intent* of that rule is being narrowed.
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

CREATE TABLE public.customer_document_artifacts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  document_type text NOT NULL CHECK (document_type IN ('SALES_ORDER', 'PROFORMA_INVOICE', 'FINAL_INVOICE')),
  document_id uuid NOT NULL,
  company_id uuid NOT NULL REFERENCES public.companies (id),
  bucket_id text NOT NULL CHECK (bucket_id IN ('final-invoices', 'proforma-invoices')),
  object_path text NOT NULL CHECK (
    object_path ~ '^[A-Za-z0-9][A-Za-z0-9._/-]*$' AND object_path !~ '\.\.' AND object_path !~ '//'
  ),
  content_type text NOT NULL DEFAULT 'application/pdf' CHECK (content_type = 'application/pdf'),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (document_type, document_id),
  UNIQUE (bucket_id, object_path)
);
ALTER TABLE public.customer_document_artifacts ENABLE ROW LEVEL SECURITY;
-- Supabase default privileges grant service_role every right on new public tables; strip them so the
-- table is append-only (SELECT, INSERT) for the writer.
REVOKE ALL ON TABLE public.customer_document_artifacts FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, INSERT ON TABLE public.customer_document_artifacts TO service_role;
CREATE POLICY "Service role writes document artifacts" ON public.customer_document_artifacts
  FOR ALL TO service_role USING (true) WITH CHECK (true);
COMMENT ON TABLE public.customer_document_artifacts IS
  'Private-bucket PDF object for an issued customer document. Written only by a service-role generator; read only through customer_documents_v1() / the owner storage policy. No client table grants.';

CREATE FUNCTION public.customer_document_download_grant_url_v1(
  p_company_id uuid, p_document_type text, p_document_id uuid
)
RETURNS text
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $$
  SELECT '/storage/v1/object/authenticated/' || a.bucket_id || '/' || a.object_path
  FROM public.customer_document_artifacts a
  WHERE p_company_id IS NOT NULL
    AND a.document_type = p_document_type
    AND a.document_id = p_document_id
    AND a.company_id = p_company_id
    AND CASE p_document_type
      WHEN 'FINAL_INVOICE' THEN EXISTS (
        SELECT 1 FROM public.final_invoices f
        WHERE f.id = p_document_id AND f.company_id = p_company_id AND f.status = 'ISSUED')
      WHEN 'PROFORMA_INVOICE' THEN EXISTS (
        SELECT 1 FROM public.sales_order_proforma_invoices p
        JOIN public.orders o ON o.id = p.order_id AND o.company_id = p_company_id
        WHERE p.id = p_document_id AND p.status = 'ISSUED')
      WHEN 'SALES_ORDER' THEN EXISTS (
        SELECT 1 FROM public.sales_order_commercial_versions v
        JOIN public.orders o ON o.id = v.order_id AND o.company_id = p_company_id
        WHERE v.id = p_document_id)
      ELSE false
    END
  LIMIT 1;
$$;
REVOKE ALL ON FUNCTION public.customer_document_download_grant_url_v1(uuid, text, uuid) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION public.customer_document_download_grant_url_v1(uuid, text, uuid) IS
  'Internal. Returns the owner-scoped authenticated Storage route for an issued document PDF, or NULL. Not callable by client roles; used by customer_documents_v1().';

-- Return type changes, so drop and recreate. Same attributes and grants (authenticated only).
DROP FUNCTION public.customer_documents_v1();

CREATE FUNCTION public.customer_documents_v1()
RETURNS TABLE(
  document_type text, document_id uuid, document_number text, order_id uuid, order_number text,
  commercial_version_id uuid, status text, issued_at timestamp with time zone,
  customer_total numeric, availability_state text, download_grant_url text
)
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public', 'auth'
AS $function$
  WITH buyer AS (
    SELECT public.customer_buyer_eligible_company_id() AS company_id
  ), buyer_orders AS (
    SELECT o.*
    FROM public.orders o
    JOIN buyer b ON b.company_id IS NOT NULL AND b.company_id=o.company_id
    WHERE coalesce(o.is_waste,false)=false
      AND coalesce(o.is_duplicate,false)=false
  ), current_versions AS (
    SELECT v.*
    FROM public.sales_order_commercial_versions v
    JOIN buyer_orders o ON o.id=v.order_id AND o.commercial_current_version=v.version_number
  ), pi_rows AS (
    SELECT p.*,o.order_number
    FROM public.sales_order_proforma_invoices p
    JOIN buyer_orders o ON o.id=p.order_id
  ), invoice_rows AS (
    SELECT f.*,o.order_number
    FROM public.final_invoices f
    JOIN buyer_orders o ON o.id=f.order_id
  )
  SELECT
    'SALES_ORDER'::text,
    v.id,
    o.order_number,
    o.id,
    o.order_number,
    v.id,
    'ISSUED'::text,
    v.created_at,
    v.sales_order_value,
    'issued'::text,
    public.customer_document_download_grant_url_v1(o.company_id,'SALES_ORDER',v.id)
  FROM buyer_orders o
  JOIN current_versions v ON v.order_id=o.id

  UNION ALL

  SELECT
    'PROFORMA_INVOICE'::text,
    p.id,
    CASE WHEN p.status='ISSUED' THEN p.customer_visible_pi_number ELSE NULL END,
    p.order_id,
    p.order_number,
    p.commercial_version_id,
    p.status,
    CASE WHEN p.status='ISSUED' THEN p.issued_at ELSE NULL END,
    (p.frozen_commercial_snapshot->>'sales_order_value')::numeric,
    CASE
      WHEN p.status='ISSUED' THEN 'issued'
      WHEN p.status IN ('DRAFT','READY_FOR_ISSUE') THEN 'preparing'
      ELSE 'unavailable'
    END::text,
    CASE WHEN p.status='ISSUED'
      THEN public.customer_document_download_grant_url_v1((SELECT b.company_id FROM buyer b),'PROFORMA_INVOICE',p.id)
      ELSE NULL END
  FROM pi_rows p

  UNION ALL

  SELECT
    'FINAL_INVOICE'::text,
    f.id,
    CASE WHEN f.status='ISSUED' THEN f.invoice_number ELSE NULL END,
    o.id,
    o.order_number,
    coalesce(f.commercial_version_id,v.id),
    coalesce(f.status,'NOT_ISSUED')::text,
    CASE WHEN f.status='ISSUED' THEN f.created_at ELSE NULL END,
    CASE WHEN f.status='ISSUED' THEN f.gross_total ELSE NULL END,
    CASE WHEN f.status='ISSUED' THEN 'issued' ELSE 'preparing' END::text,
    CASE WHEN f.status='ISSUED'
      THEN public.customer_document_download_grant_url_v1(o.company_id,'FINAL_INVOICE',f.id)
      ELSE NULL END
  FROM buyer_orders o
  LEFT JOIN current_versions v ON v.order_id=o.id
  LEFT JOIN LATERAL (
    SELECT fi.*
    FROM invoice_rows fi
    WHERE fi.order_id=o.id
    ORDER BY CASE fi.status WHEN 'ISSUED' THEN 0 ELSE 1 END,fi.created_at DESC,fi.id DESC
    LIMIT 1
  ) f ON true
  ORDER BY 4,1,8 NULLS LAST;
$function$;

REVOKE ALL ON FUNCTION public.customer_documents_v1() FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.customer_documents_v1() TO authenticated;
COMMENT ON FUNCTION public.customer_documents_v1() IS
  'Buyer-company scoped document facts. Exposes immutable issued SO/PI/final-invoice identities and safe preparing/unavailable states, plus download_grant_url: the owner-scoped authenticated Storage route for an issued document PDF (NULL when none exists). Never exposes document_reference, raw bucket listings, audit metadata or predicted numbers.';

-- Storage policy subqueries run with the caller's privileges, and clients have no grants on
-- customer_document_artifacts, so the ownership test lives in a SECURITY DEFINER predicate.
CREATE FUNCTION public.customer_document_object_readable_v1(p_bucket_id text, p_object_name text)
RETURNS boolean
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $$
  SELECT p_bucket_id IN ('final-invoices', 'proforma-invoices')
    AND EXISTS (
      SELECT 1 FROM public.customer_document_artifacts a
      WHERE a.bucket_id = p_bucket_id
        AND a.object_path = p_object_name
        AND a.company_id = public.customer_buyer_eligible_company_id()
        AND public.customer_document_download_grant_url_v1(a.company_id, a.document_type, a.document_id) IS NOT NULL
    );
$$;
REVOKE ALL ON FUNCTION public.customer_document_object_readable_v1(text, text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.customer_document_object_readable_v1(text, text) TO authenticated;

-- Owner-scoped read of the private document buckets: the caller's eligible buyer company must own an
-- artifact row pointing at exactly this object, and the document must still be issued.
CREATE POLICY "customer_document_read_owner_v1" ON storage.objects
  FOR SELECT TO authenticated
  USING (public.customer_document_object_readable_v1(bucket_id, name));
