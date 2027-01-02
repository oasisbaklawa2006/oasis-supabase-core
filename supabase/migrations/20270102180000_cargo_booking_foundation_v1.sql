-- Cargo booking foundation: logistics providers, freight quotes, the buyer's
-- choice and a tracking timeline. Quotes and tracking events are written only by
-- server-side provider adapters (service_role). Buyers use the RPCs below.
-- Providers start inactive until their API account is connected.
BEGIN;
SET LOCAL lock_timeout = '5s';

CREATE TABLE public.logistics_providers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code text NOT NULL UNIQUE CHECK (code ~ '^[a-z0-9_]{2,40}$'),
  name text NOT NULL CHECK (length(btrim(name)) BETWEEN 1 AND 120),
  is_active boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT statement_timestamp()
);

INSERT INTO public.logistics_providers (code, name) VALUES
  ('delhivery', 'Delhivery'),
  ('shiprocket_cargo', 'Shiprocket Cargo');

CREATE TABLE public.freight_quotes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  provider_id uuid NOT NULL REFERENCES public.logistics_providers(id) ON DELETE RESTRICT,
  service_code text NOT NULL,
  carrier_name text NOT NULL,
  transport_mode text NOT NULL CHECK (transport_mode IN ('surface', 'air', 'rail')),
  transit_days integer NOT NULL CHECK (transit_days BETWEEN 0 AND 60),
  freight_amount numeric(12,2) NOT NULL CHECK (freight_amount >= 0),
  -- NULL premium means the provider offers no cover on this service.
  insurance_premium numeric(12,2) CHECK (insurance_premium >= 0),
  insurance_terms text,
  carrier_rating numeric(3,2) CHECK (carrier_rating BETWEEN 0 AND 5),
  rating_source text CHECK (rating_source IN ('provider', 'oasis')),
  is_estimate boolean NOT NULL DEFAULT true,
  quoted_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  expires_at timestamptz NOT NULL,
  CONSTRAINT freight_quotes_rating_has_source CHECK ((carrier_rating IS NULL) = (rating_source IS NULL)),
  CONSTRAINT freight_quotes_cover_has_terms CHECK (insurance_premium IS NULL OR nullif(btrim(insurance_terms), '') IS NOT NULL)
);
CREATE INDEX freight_quotes_order_idx ON public.freight_quotes (order_id, expires_at);

-- One current choice per order. Amounts are copied so a later re-quote cannot
-- change what the buyer agreed to.
CREATE TABLE public.order_freight_selections (
  order_id uuid PRIMARY KEY REFERENCES public.orders(id) ON DELETE CASCADE,
  -- Either a quote from our shipping portal, or the buyer's own transporter.
  quote_id uuid REFERENCES public.freight_quotes(id) ON DELETE RESTRICT,
  -- Copied from customer_saved_transporters so a later edit or delete there
  -- cannot change the handover the buyer asked for.
  own_transporter_name text,
  own_transporter_account text,
  insurance_selected boolean NOT NULL,
  freight_amount numeric(12,2) NOT NULL,
  insurance_premium numeric(12,2) NOT NULL DEFAULT 0,
  selected_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  selected_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  CONSTRAINT order_freight_selections_one_kind CHECK ((quote_id IS NULL) <> (own_transporter_name IS NULL))
);

CREATE TABLE public.shipment_tracking_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  provider_id uuid NOT NULL REFERENCES public.logistics_providers(id) ON DELETE RESTRICT,
  tracking_number text NOT NULL,
  status text NOT NULL CHECK (status IN ('booked', 'picked_up', 'in_transit', 'out_for_delivery', 'delivered', 'exception', 'returned', 'cancelled')),
  location text,
  occurred_at timestamptz NOT NULL,
  external_event_id text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  UNIQUE (provider_id, external_event_id)
);
CREATE INDEX shipment_tracking_events_order_idx ON public.shipment_tracking_events (order_id, occurred_at);

-- What a logistics partner pushed, kept as received until it is processed.
CREATE TABLE public.logistics_webhook_inbox (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  provider_code text NOT NULL REFERENCES public.logistics_providers(code),
  stream text NOT NULL CHECK (stream IN ('shipment', 'tracking', 'pod')),
  payload jsonb NOT NULL,
  body_sha256 text NOT NULL,
  received_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  processed_at timestamptz,
  UNIQUE (provider_code, stream, body_sha256)
);

DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['logistics_providers', 'freight_quotes', 'order_freight_selections', 'shipment_tracking_events', 'logistics_webhook_inbox'] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC, anon, authenticated', t);
    EXECUTE format('GRANT SELECT ON public.%I TO authenticated', t);
    EXECUTE format('GRANT ALL ON public.%I TO service_role', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR SELECT TO authenticated USING (public.is_internal_staff(auth.uid()))', t || '_staff_read', t);
  END LOOP;
END $$;

CREATE FUNCTION public.customer_freight_quotes_v1(p_order_id uuid)
RETURNS TABLE(
  quote_id uuid, provider_name text, carrier_name text, transport_mode text, transit_days integer,
  freight_amount numeric, insurance_premium numeric, insurance_terms text,
  carrier_rating numeric, rating_source text, is_estimate boolean, expires_at timestamptz,
  is_selected boolean, insurance_selected boolean
)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_company uuid := public.customer_buyer_eligible_company_id();
BEGIN
  IF v_company IS NULL THEN
    RAISE EXCEPTION 'BUYER_FREIGHT_ELIGIBILITY_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.orders o WHERE o.id = p_order_id AND o.company_id = v_company) THEN
    RAISE EXCEPTION 'BUYER_FREIGHT_ORDER_NOT_FOUND' USING ERRCODE = 'P0001';
  END IF;
  RETURN QUERY
    SELECT q.id, p.name, q.carrier_name, q.transport_mode, q.transit_days,
           q.freight_amount, q.insurance_premium, q.insurance_terms,
           q.carrier_rating, q.rating_source, q.is_estimate, q.expires_at,
           s.quote_id IS NOT NULL, coalesce(s.insurance_selected, false)
    FROM public.freight_quotes q
    JOIN public.logistics_providers p ON p.id = q.provider_id
    LEFT JOIN public.order_freight_selections s ON s.order_id = q.order_id AND s.quote_id = q.id
    WHERE q.order_id = p_order_id
      -- the chosen quote stays visible after it expires
      AND (s.quote_id IS NOT NULL OR (p.is_active AND q.expires_at > statement_timestamp()))
    ORDER BY q.freight_amount, q.transit_days, q.id;
END;
$$;

CREATE FUNCTION public.customer_select_freight_quote_v1(p_quote_id uuid, p_with_insurance boolean)
RETURNS TABLE(order_id uuid, quote_id uuid, insurance_selected boolean, freight_amount numeric, insurance_premium numeric)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
#variable_conflict use_column
DECLARE
  v_company uuid := public.customer_buyer_eligible_company_id();
  v_quote public.freight_quotes%ROWTYPE;
  v_status text;
  v_insure boolean := coalesce(p_with_insurance, false);
BEGIN
  IF v_company IS NULL THEN
    RAISE EXCEPTION 'BUYER_FREIGHT_ELIGIBILITY_REQUIRED' USING ERRCODE = '42501';
  END IF;

  SELECT q.* INTO v_quote
  FROM public.freight_quotes q
  JOIN public.orders o ON o.id = q.order_id AND o.company_id = v_company
  JOIN public.logistics_providers p ON p.id = q.provider_id AND p.is_active
  WHERE q.id = p_quote_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'BUYER_FREIGHT_QUOTE_NOT_FOUND' USING ERRCODE = 'P0001';
  END IF;

  -- Lock the order so dispatch cannot happen between the check and the write.
  SELECT lower(o.status::text) INTO v_status FROM public.orders o WHERE o.id = v_quote.order_id FOR UPDATE;
  IF v_status IN ('dispatched', 'delivered', 'closed', 'completed', 'cancelled')
     OR EXISTS (SELECT 1 FROM public.shipment_tracking_events e
                WHERE e.order_id = v_quote.order_id AND e.status <> 'cancelled') THEN
    RAISE EXCEPTION 'BUYER_FREIGHT_LOCKED' USING ERRCODE = 'P0001';
  END IF;
  IF v_quote.expires_at <= statement_timestamp() THEN
    RAISE EXCEPTION 'BUYER_FREIGHT_QUOTE_EXPIRED' USING ERRCODE = 'P0001';
  END IF;
  IF v_insure AND v_quote.insurance_premium IS NULL THEN
    RAISE EXCEPTION 'BUYER_FREIGHT_INSURANCE_UNAVAILABLE' USING ERRCODE = 'P0001';
  END IF;

  INSERT INTO public.order_freight_selections AS s
    (order_id, quote_id, insurance_selected, freight_amount, insurance_premium, selected_by)
  VALUES (v_quote.order_id, v_quote.id, v_insure, v_quote.freight_amount,
          CASE WHEN v_insure THEN v_quote.insurance_premium ELSE 0 END, auth.uid())
  ON CONFLICT (order_id) DO UPDATE SET
    quote_id = excluded.quote_id,
    own_transporter_name = NULL,
    own_transporter_account = NULL,
    insurance_selected = excluded.insurance_selected,
    freight_amount = excluded.freight_amount,
    insurance_premium = excluded.insurance_premium,
    selected_by = excluded.selected_by,
    selected_at = statement_timestamp();

  RETURN QUERY SELECT s.order_id, s.quote_id, s.insurance_selected, s.freight_amount, s.insurance_premium
  FROM public.order_freight_selections s WHERE s.order_id = v_quote.order_id;
END;
$$;

CREATE FUNCTION public.customer_shipment_tracking_v1(p_order_id uuid)
RETURNS TABLE(provider_name text, tracking_number text, status text, location text, occurred_at timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_company uuid := public.customer_buyer_eligible_company_id();
BEGIN
  IF v_company IS NULL THEN
    RAISE EXCEPTION 'BUYER_FREIGHT_ELIGIBILITY_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.orders o WHERE o.id = p_order_id AND o.company_id = v_company) THEN
    RAISE EXCEPTION 'BUYER_FREIGHT_ORDER_NOT_FOUND' USING ERRCODE = 'P0001';
  END IF;
  RETURN QUERY
    SELECT p.name, e.tracking_number, e.status, e.location, e.occurred_at
    FROM public.shipment_tracking_events e
    JOIN public.logistics_providers p ON p.id = e.provider_id
    WHERE e.order_id = p_order_id
    ORDER BY e.occurred_at DESC, e.id;
END;
$$;

CREATE FUNCTION public.customer_select_own_transporter_v1(p_order_id uuid, p_transporter_id uuid)
RETURNS TABLE(order_id uuid, transporter_name text, account_number text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
#variable_conflict use_column
DECLARE
  v_company uuid := public.customer_buyer_eligible_company_id();
  v_status text;
  v_name text;
  v_account text;
BEGIN
  IF v_company IS NULL THEN
    RAISE EXCEPTION 'BUYER_FREIGHT_ELIGIBILITY_REQUIRED' USING ERRCODE = '42501';
  END IF;

  SELECT lower(o.status::text) INTO v_status FROM public.orders o
  WHERE o.id = p_order_id AND o.company_id = v_company FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'BUYER_FREIGHT_ORDER_NOT_FOUND' USING ERRCODE = 'P0001';
  END IF;
  IF v_status IN ('dispatched', 'delivered', 'closed', 'completed', 'cancelled')
     OR EXISTS (SELECT 1 FROM public.shipment_tracking_events e
                WHERE e.order_id = p_order_id AND e.status <> 'cancelled') THEN
    RAISE EXCEPTION 'BUYER_FREIGHT_LOCKED' USING ERRCODE = 'P0001';
  END IF;

  SELECT btrim(t.transporter_name), nullif(btrim(t.account_number), '') INTO v_name, v_account
  FROM public.customer_saved_transporters t
  WHERE t.id = p_transporter_id AND t.company_id = v_company AND t.is_active;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'BUYER_FREIGHT_TRANSPORTER_NOT_FOUND' USING ERRCODE = 'P0001';
  END IF;

  INSERT INTO public.order_freight_selections AS s
    (order_id, own_transporter_name, own_transporter_account, insurance_selected, freight_amount, insurance_premium, selected_by)
  VALUES (p_order_id, v_name, v_account, false, 0, 0, auth.uid())
  ON CONFLICT (order_id) DO UPDATE SET
    quote_id = NULL,
    own_transporter_name = excluded.own_transporter_name,
    own_transporter_account = excluded.own_transporter_account,
    insurance_selected = false,
    freight_amount = 0,
    insurance_premium = 0,
    selected_by = excluded.selected_by,
    selected_at = statement_timestamp();

  RETURN QUERY SELECT p_order_id, v_name, v_account;
END;
$$;

-- What the buyer chose for this order, and whether it can still be changed.
CREATE FUNCTION public.customer_delivery_choice_v1(p_order_id uuid)
RETURNS TABLE(choice text, transporter_name text, account_number text, locked boolean)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, auth
AS $$
DECLARE v_company uuid := public.customer_buyer_eligible_company_id();
BEGIN
  IF v_company IS NULL THEN
    RAISE EXCEPTION 'BUYER_FREIGHT_ELIGIBILITY_REQUIRED' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
    SELECT CASE WHEN s.order_id IS NULL THEN NULL
                WHEN s.quote_id IS NULL THEN 'own_transporter'
                ELSE 'oasis_shipping' END,
           s.own_transporter_name, s.own_transporter_account,
           lower(o.status::text) IN ('dispatched', 'delivered', 'closed', 'completed', 'cancelled')
             OR EXISTS (SELECT 1 FROM public.shipment_tracking_events e
                        WHERE e.order_id = o.id AND e.status <> 'cancelled')
    FROM public.orders o
    LEFT JOIN public.order_freight_selections s ON s.order_id = o.id
    WHERE o.id = p_order_id AND o.company_id = v_company;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'BUYER_FREIGHT_ORDER_NOT_FOUND' USING ERRCODE = 'P0001';
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.customer_select_own_transporter_v1(uuid, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.customer_delivery_choice_v1(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.customer_select_own_transporter_v1(uuid, uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.customer_delivery_choice_v1(uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.customer_freight_quotes_v1(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.customer_select_freight_quote_v1(uuid, boolean) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.customer_shipment_tracking_v1(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.customer_freight_quotes_v1(uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.customer_select_freight_quote_v1(uuid, boolean) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.customer_shipment_tracking_v1(uuid) TO authenticated, service_role;

COMMIT;
