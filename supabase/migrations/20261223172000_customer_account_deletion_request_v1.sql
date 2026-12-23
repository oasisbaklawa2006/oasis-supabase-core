-- Buyer App gap BA-19: let a customer ask for account deletion inside the app.
--
-- This records and tracks a request. It deletes, disables or anonymises nothing: orders, invoices and tax records have
-- their own retention duties, so an administrator carries out the deletion and then records the outcome here.
--
-- Any signed-in customer may ask, including one whose company is unapproved or frozen. Internal staff may not.

CREATE TABLE IF NOT EXISTS public.customer_account_deletion_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  -- Kept when the login itself is deleted, so the request and its outcome remain on record.
  user_id uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  company_id uuid REFERENCES public.companies(id) ON DELETE SET NULL,
  reason text CHECK (reason IS NULL OR length(reason) BETWEEN 1 AND 500),
  status text NOT NULL DEFAULT 'requested'
    CHECK (status IN ('requested', 'in_review', 'completed', 'rejected', 'cancelled')),
  requested_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  decided_at timestamptz,
  decided_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  decision_note text CHECK (decision_note IS NULL OR length(decision_note) BETWEEN 1 AND 1000),
  updated_at timestamptz NOT NULL DEFAULT statement_timestamp()
);

CREATE UNIQUE INDEX IF NOT EXISTS customer_account_deletion_requests_one_open_uidx
  ON public.customer_account_deletion_requests (user_id)
  WHERE status IN ('requested', 'in_review');
CREATE INDEX IF NOT EXISTS customer_account_deletion_requests_user_idx
  ON public.customer_account_deletion_requests (user_id, requested_at DESC);
CREATE INDEX IF NOT EXISTS customer_account_deletion_requests_company_idx
  ON public.customer_account_deletion_requests (company_id);
CREATE INDEX IF NOT EXISTS customer_account_deletion_requests_decided_by_idx
  ON public.customer_account_deletion_requests (decided_by);

ALTER TABLE public.customer_account_deletion_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.customer_account_deletion_requests FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.customer_account_deletion_requests TO service_role;

COMMENT ON TABLE public.customer_account_deletion_requests IS
  'Customer requests to delete their account. No direct client access: customers and administrators use the RPCs.';

-- The caller's latest request, without the administrator's identity or internal note.
CREATE OR REPLACE FUNCTION public.customer_account_deletion_status_v1()
RETURNS TABLE(request_id uuid, status text, requested_at timestamptz, decided_at timestamptz)
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
  SELECT r.id, r.status, r.requested_at, r.decided_at
  FROM public.customer_account_deletion_requests r
  WHERE r.user_id = auth.uid()
  ORDER BY r.requested_at DESC, r.id DESC
  LIMIT 1;
$function$;

-- Idempotent: while a request is open, asking again returns it.
CREATE OR REPLACE FUNCTION public.request_customer_account_deletion_v1(p_reason text DEFAULT NULL)
RETURNS TABLE(request_id uuid, status text, requested_at timestamptz, already_requested boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
  v_row public.customer_account_deletion_requests%rowtype;
  v_existing boolean := false;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'AUTH_REQUIRED: authentication required' USING ERRCODE = '28000';
  END IF;
  IF public.is_internal_staff(v_uid) OR public.is_admin() THEN
    RAISE EXCEPTION 'ACCOUNT_DELETION_CUSTOMER_ONLY' USING ERRCODE = '42501';
  END IF;
  IF length(v_reason) > 500 THEN
    RAISE EXCEPTION 'ACCOUNT_DELETION_REASON_TOO_LONG' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('customer-account-deletion-v1:' || v_uid::text, 0));

  SELECT r.* INTO v_row
  FROM public.customer_account_deletion_requests r
  WHERE r.user_id = v_uid AND r.status IN ('requested', 'in_review');
  v_existing := FOUND;

  IF NOT v_existing THEN
    INSERT INTO public.customer_account_deletion_requests AS r (user_id, company_id, reason)
    VALUES (v_uid, (SELECT p.company_id FROM public.profiles p WHERE p.id = v_uid), v_reason)
    RETURNING r.* INTO v_row;
  END IF;

  RETURN QUERY SELECT v_row.id, v_row.status, v_row.requested_at, v_existing;
END;
$function$;

-- The customer may change their mind until an administrator starts work on the request.
CREATE OR REPLACE FUNCTION public.cancel_customer_account_deletion_v1()
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'AUTH_REQUIRED: authentication required' USING ERRCODE = '28000';
  END IF;
  UPDATE public.customer_account_deletion_requests r
  SET status = 'cancelled', updated_at = statement_timestamp()
  WHERE r.user_id = auth.uid() AND r.status = 'requested';
  RETURN FOUND;
END;
$function$;

-- What an administrator needs to work the queue: open requests first, oldest first.
CREATE OR REPLACE FUNCTION public.list_customer_account_deletion_requests_v1(p_include_closed boolean DEFAULT false)
RETURNS TABLE(
  request_id uuid, user_id uuid, customer_name text, company_id uuid, company_name text, reason text, status text,
  requested_at timestamptz, decided_at timestamptz, decided_by uuid, decision_note text
)
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'ACCOUNT_DELETION_ADMIN_REQUIRED' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
  SELECT r.id, r.user_id, p.full_name::text, r.company_id, c.business_name::text, r.reason, r.status,
         r.requested_at, r.decided_at, r.decided_by, r.decision_note
  FROM public.customer_account_deletion_requests r
  LEFT JOIN public.profiles p ON p.id = r.user_id
  LEFT JOIN public.companies c ON c.id = r.company_id
  WHERE coalesce(p_include_closed, false) OR r.status IN ('requested', 'in_review')
  ORDER BY (r.status IN ('requested', 'in_review')) DESC, r.requested_at, r.id;
END;
$function$;

-- Administrator bookkeeping only. 'completed' records that the deletion was carried out; it does not perform it.
CREATE OR REPLACE FUNCTION public.decide_customer_account_deletion_v1(
  p_request_id uuid, p_status text, p_note text DEFAULT NULL
)
RETURNS TABLE(request_id uuid, status text, decided_at timestamptz)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_row public.customer_account_deletion_requests%rowtype;
  v_status text := lower(btrim(coalesce(p_status, '')));
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'ACCOUNT_DELETION_ADMIN_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF v_status NOT IN ('in_review', 'completed', 'rejected') THEN
    RAISE EXCEPTION 'ACCOUNT_DELETION_STATUS_INVALID' USING ERRCODE = '22023';
  END IF;
  IF (v_status IN ('completed', 'rejected') AND v_note IS NULL) OR length(v_note) > 1000 THEN
    RAISE EXCEPTION 'ACCOUNT_DELETION_NOTE_REQUIRED' USING ERRCODE = '22023';
  END IF;

  SELECT r.* INTO v_row FROM public.customer_account_deletion_requests r WHERE r.id = p_request_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'ACCOUNT_DELETION_REQUEST_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;
  IF v_row.status = v_status THEN
    RETURN QUERY SELECT v_row.id, v_row.status, v_row.decided_at;
    RETURN;
  END IF;
  -- Only an open request moves, and it never goes back to 'requested'.
  IF v_row.status NOT IN ('requested', 'in_review') THEN
    RAISE EXCEPTION 'ACCOUNT_DELETION_REQUEST_CLOSED' USING ERRCODE = '55000';
  END IF;

  UPDATE public.customer_account_deletion_requests r
  SET status = v_status,
      decided_at = statement_timestamp(),
      decided_by = auth.uid(),
      decision_note = coalesce(v_note, r.decision_note),
      updated_at = statement_timestamp()
  WHERE r.id = p_request_id
  RETURNING r.* INTO v_row;

  RETURN QUERY SELECT v_row.id, v_row.status, v_row.decided_at;
END;
$function$;

REVOKE ALL ON FUNCTION public.customer_account_deletion_status_v1() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.request_customer_account_deletion_v1(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cancel_customer_account_deletion_v1() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.list_customer_account_deletion_requests_v1(boolean) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.decide_customer_account_deletion_v1(uuid, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.customer_account_deletion_status_v1() TO authenticated;
GRANT EXECUTE ON FUNCTION public.request_customer_account_deletion_v1(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cancel_customer_account_deletion_v1() TO authenticated;
GRANT EXECUTE ON FUNCTION public.list_customer_account_deletion_requests_v1(boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.decide_customer_account_deletion_v1(uuid, text, text) TO authenticated;

NOTIFY pgrst, 'reload schema';
