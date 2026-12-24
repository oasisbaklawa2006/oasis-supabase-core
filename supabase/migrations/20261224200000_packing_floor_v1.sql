-- Packing and Assembly order wall: the data behind the department TV and its phone and desktop screens.
--
-- Today the wall is paper slips. b2b_assembly_jobs is the governed stock path, but it needs an inventory
-- profile per product, Production has none, and no order creates a job by itself. This wall works without
-- them: an order appears when it enters production, the floor asks the ready-goods store (RGS) and the
-- third-party store (3PGS) for material, and the stores answer.
--
-- It records work on the floor only. It moves no stock, changes no order status and holds no prices.
-- Stock keeps moving through the governed assembly and dispatch functions.

BEGIN;

-- ---------------------------------------------------------------- tables
CREATE TABLE public.packing_floor_settings (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  emergency_minutes integer NOT NULL DEFAULT 30 CHECK (emergency_minutes BETWEEN 0 AND 1440),
  -- Orders carry a dispatch date but no time. This time is used until the floor sets one.
  default_dispatch_time time NOT NULL DEFAULT '18:00',
  in_charge uuid REFERENCES public.users(id) ON DELETE SET NULL,
  in_charge_since timestamptz
);
INSERT INTO public.packing_floor_settings DEFAULT VALUES;

CREATE TABLE public.packing_floor_orders (
  order_id uuid PRIMARY KEY REFERENCES public.orders(id) ON DELETE CASCADE,
  source_channel text NOT NULL DEFAULT 'b2b'
    CHECK (source_channel IN ('d2c', 'corporate', 'wedding', 'b2b', 'outlet')),
  dispatch_due_at timestamptz,
  priority boolean NOT NULL DEFAULT false,
  entered_at timestamptz NOT NULL DEFAULT now(),
  accepted_at timestamptz,
  accepted_by uuid REFERENCES public.users(id) ON DELETE SET NULL,
  closed_at timestamptz,
  closed_reason text CHECK (closed_reason IN ('completed', 'cancelled')),
  CHECK ((closed_at IS NULL) = (closed_reason IS NULL))
);
CREATE INDEX packing_floor_orders_open_idx ON public.packing_floor_orders (entered_at) WHERE closed_at IS NULL;

CREATE TABLE public.packing_floor_items (
  order_item_id uuid PRIMARY KEY REFERENCES public.order_items(id) ON DELETE CASCADE,
  customisation text CHECK (char_length(customisation) <= 300),
  bom_sent_at timestamptz,
  made_qty numeric NOT NULL DEFAULT 0 CHECK (made_qty >= 0),
  sent_qty numeric NOT NULL DEFAULT 0 CHECK (sent_qty >= 0),
  CHECK (sent_qty <= made_qty)
);

CREATE TABLE public.packing_floor_requests (
  order_item_id uuid NOT NULL REFERENCES public.order_items(id) ON DELETE CASCADE,
  store text NOT NULL CHECK (store IN ('RGS', '3PGS')),
  status text NOT NULL DEFAULT 'requested'
    CHECK (status IN ('requested', 'promised', 'ready', 'unavailable', 'collected')),
  requested_at timestamptz NOT NULL DEFAULT now(),
  promised_at timestamptz,
  ready_at timestamptz,
  collected_at timestamptz,
  note text CHECK (char_length(note) <= 300),
  PRIMARY KEY (order_item_id, store),
  CHECK (status <> 'promised' OR promised_at IS NOT NULL)
);

CREATE TABLE public.packing_floor_tables (
  code text PRIMARY KEY CHECK (code ~ '^[A-Z0-9_]{1,20}$'),
  label text NOT NULL,
  position integer NOT NULL,
  order_item_id uuid REFERENCES public.order_items(id) ON DELETE SET NULL,
  assigned_at timestamptz
);
INSERT INTO public.packing_floor_tables (code, label, position)
VALUES ('T1', 'Table 1', 1), ('T2', 'Table 2', 2), ('T3', 'Table 3', 3), ('T4', 'Table 4', 4);

CREATE TABLE public.packing_floor_extra_stock (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  quantity_built numeric NOT NULL CHECK (quantity_built > 0),
  quantity_left numeric NOT NULL CHECK (quantity_left >= 0),
  location text CHECK (char_length(location) <= 80),
  built_at timestamptz NOT NULL DEFAULT now(),
  CHECK (quantity_left <= quantity_built)
);
CREATE INDEX packing_floor_extra_stock_left_idx ON public.packing_floor_extra_stock (product_id) WHERE quantity_left > 0;

-- Append-only record of every action. It is also the retry guard and the day's production copy.
CREATE TABLE public.packing_floor_events (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  idempotency_key uuid UNIQUE,
  actor_id uuid,
  action text NOT NULL,
  order_id uuid,
  order_item_id uuid,
  product_id uuid,
  quantity numeric,
  args jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX packing_floor_events_created_idx ON public.packing_floor_events (created_at);

DO $do$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['settings', 'orders', 'items', 'requests', 'tables', 'extra_stock', 'events'] LOOP
    EXECUTE format('ALTER TABLE public.packing_floor_%s ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('REVOKE ALL ON TABLE public.packing_floor_%s FROM PUBLIC, anon, authenticated, service_role', t);
    EXECUTE format('GRANT SELECT ON TABLE public.packing_floor_%s TO service_role', t);
  END LOOP;
END $do$;

COMMENT ON TABLE public.packing_floor_orders IS
  'Orders on the Packing and Assembly wall. Read with packing_floor_board_v1, changed only by packing_floor_command_v1 and the orders trigger. Moves no stock.';

-- ---------------------------------------------------------------- the department TV
CREATE OR REPLACE FUNCTION public.is_canonical_tv_group(p_group text)
 RETURNS boolean
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT p_group = ANY (ARRAY[
    'BAKERY', 'CHOCOLATES_CONFECTIONERY', 'FUSION_SWEETS',
    'ARABIC_SWEETS', 'SEASONED_NUTS_MIXES', 'RGS', 'PACKING_ASSEMBLY'
  ]);
$function$;

-- ---------------------------------------------------------------- who may do what
-- floor: runs the wall. RGS / 3PGS: answers that store's requests. view: reads only.
CREATE FUNCTION public.packing_floor_can(p_scope text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT EXISTS (
    SELECT 1 FROM public.users u
    WHERE u.id = auth.uid() AND u.is_active IS TRUE AND u.deleted_at IS NULL
      AND upper(btrim(u.role)) = ANY (CASE p_scope
        WHEN 'manage' THEN ARRAY['SUPER_ADMIN', 'ADMIN', 'OPERATIONS_MANAGER', 'PRODUCTION_MANAGER',
          'HOD_ASSEMBLY', 'ASSEMBLY_MANAGER']
        WHEN 'floor' THEN ARRAY['SUPER_ADMIN', 'ADMIN', 'OPERATIONS_MANAGER', 'PRODUCTION_MANAGER',
          'HOD_ASSEMBLY', 'ASSEMBLY_MANAGER', 'PACKING_SUPERVISOR']
        WHEN 'RGS' THEN ARRAY['SUPER_ADMIN', 'ADMIN', 'OPERATIONS_MANAGER', 'INVENTORY_MANAGER',
          'STORE_INCHARGE', 'STORE_READY_GOODS', 'RGS_ADMIN']
        WHEN '3PGS' THEN ARRAY['SUPER_ADMIN', 'ADMIN', 'OPERATIONS_MANAGER', 'INVENTORY_MANAGER',
          'STORE_INCHARGE', 'STORE_3RD_PARTY']
        WHEN 'view' THEN ARRAY['SUPER_ADMIN', 'ADMIN', 'OPERATIONS_MANAGER', 'PRODUCTION_MANAGER',
          'HOD_ASSEMBLY', 'ASSEMBLY_MANAGER', 'PACKING_SUPERVISOR', 'INVENTORY_MANAGER', 'STORE_INCHARGE',
          'STORE_READY_GOODS', 'RGS_ADMIN', 'STORE_3RD_PARTY', 'DISPATCH_MANAGER', 'DISPATCH_INCHARGE',
          'DISPATCH_HEAD', 'TV_3PGS']
        ELSE ARRAY[]::text[] END)
  );
$function$;
REVOKE ALL ON FUNCTION public.packing_floor_can(text) FROM PUBLIC, anon, authenticated, service_role;

-- Lines the department packs. Component and support lines belong to the stores.
CREATE FUNCTION public.packing_floor_is_wall_line(p_task_type text, p_notes text, p_quantity numeric)
 RETURNS boolean
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT coalesce(lower(p_task_type), 'customer') = 'customer'
    AND coalesce(p_notes, '') NOT LIKE 'BOM_COMPONENT:%'
    AND p_quantity > 0;
$function$;
REVOKE ALL ON FUNCTION public.packing_floor_is_wall_line(text, text, numeric) FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------- orders reach the wall by themselves
CREATE FUNCTION public.packing_floor_follow_order()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_status text := lower(coalesce(NEW.status, ''));
BEGIN
  IF TG_OP = 'UPDATE' AND NEW.status IS NOT DISTINCT FROM OLD.status THEN
    RETURN NULL;
  END IF;
  -- The wall is a view of the order. A fault here must never stop an order from moving.
  BEGIN
    IF v_status IN ('manufacturing', 'in_production', 'packing', 'assembled')
       AND NOT NEW.is_waste AND NOT NEW.is_duplicate THEN
      INSERT INTO public.packing_floor_orders (order_id) VALUES (NEW.id)
      ON CONFLICT (order_id) DO UPDATE SET closed_at = NULL, closed_reason = NULL
        WHERE public.packing_floor_orders.closed_reason = 'cancelled';
    ELSIF v_status IN ('cancelled', 'canceled', 'rejected') THEN
      UPDATE public.packing_floor_orders SET closed_at = now(), closed_reason = 'cancelled'
      WHERE order_id = NEW.id AND closed_at IS NULL;
    ELSIF v_status IN ('dispatched', 'in_transit', 'delivered', 'completed', 'closed') THEN
      UPDATE public.packing_floor_orders SET closed_at = now(), closed_reason = 'completed'
      WHERE order_id = NEW.id AND closed_at IS NULL;
    END IF;
    UPDATE public.packing_floor_tables t SET order_item_id = NULL, assigned_at = NULL
    FROM public.order_items i, public.packing_floor_orders f
    WHERE t.order_item_id = i.id AND i.order_id = NEW.id AND f.order_id = NEW.id AND f.closed_at IS NOT NULL;
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'packing floor did not follow order %: %', NEW.id, SQLERRM;
  END;
  RETURN NULL;
END;
$function$;
REVOKE ALL ON FUNCTION public.packing_floor_follow_order() FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER trg_packing_floor_follow_order
  AFTER INSERT OR UPDATE OF status ON public.orders
  FOR EACH ROW EXECUTE FUNCTION public.packing_floor_follow_order();

-- ---------------------------------------------------------------- read the wall
CREATE FUNCTION public.packing_floor_board_v1()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_settings public.packing_floor_settings%ROWTYPE;
  v_today timestamptz := date_trunc('day', now() AT TIME ZONE 'Asia/Kolkata') AT TIME ZONE 'Asia/Kolkata';
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT (public.packing_floor_can('view')
     OR coalesce(public.current_tv_group() IN ('PACKING_ASSEMBLY', 'RGS'), false)) THEN
    RAISE EXCEPTION 'PACKING_FLOOR_ROLE_REQUIRED' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO v_settings FROM public.packing_floor_settings;

  WITH shown AS (
    SELECT f.*, o.order_number,
      coalesce(f.dispatch_due_at,
        (coalesce(o.admin_promised_date, o.requested_dispatch_date, o.system_estimated_date, o.estimated_despatch_date)
          + v_settings.default_dispatch_time) AT TIME ZONE 'Asia/Kolkata') AS due_at
    FROM public.packing_floor_orders f JOIN public.orders o ON o.id = f.order_id
    -- A finished slip stays long enough for the floor to see it struck off.
    WHERE f.closed_at IS NULL OR f.closed_at > now() - interval '2 hours'
  ), lines AS (
    SELECT i.order_id, i.id, jsonb_build_object(
      'id', i.id, 'product_id', i.product_id,
      'name', coalesce(nullif(btrim(p.short_name), ''), p.name, 'Product not linked'),
      'image_url', coalesce(p.image_url, p.hero_image_url),
      'quantity', i.quantity, 'pack_size', i.pack_size,
      'customisation', w.customisation, 'bom_sent_at', w.bom_sent_at,
      'made_qty', coalesce(w.made_qty, 0), 'sent_qty', coalesce(w.sent_qty, 0),
      'requests', coalesce((SELECT jsonb_agg(jsonb_build_object('store', r.store, 'status', r.status,
          'requested_at', r.requested_at, 'promised_at', r.promised_at, 'ready_at', r.ready_at,
          'collected_at', r.collected_at, 'note', r.note) ORDER BY r.store DESC)
        FROM public.packing_floor_requests r WHERE r.order_item_id = i.id), '[]'::jsonb),
      'components', coalesce((SELECT jsonb_agg(jsonb_build_object(
          'name', coalesce(b.component_name, c.name), 'quantity', b.quantity_per_unit * i.quantity,
          'store', CASE WHEN b.source_store_code = '3PGS' OR b.source_department = 'third_party_goods_store' THEN '3PGS'
            WHEN b.source_store_code = 'FINISHED_GOODS' OR b.source_department = 'ready_goods_store' THEN 'RGS' END)
          ORDER BY coalesce(b.component_name, c.name))
        FROM public.product_bom b LEFT JOIN public.products c ON c.id = b.component_product_id
        WHERE b.product_id = i.product_id AND b.effective_from <= now()
          AND (b.effective_until IS NULL OR b.effective_until > now())), '[]'::jsonb)
    ) AS line, coalesce(p.name, '') AS sort_name
    FROM shown s JOIN public.order_items i ON i.order_id = s.order_id
    LEFT JOIN public.products p ON p.id = i.product_id
    LEFT JOIN public.packing_floor_items w ON w.order_item_id = i.id
    WHERE public.packing_floor_is_wall_line(i.task_type, i.notes, i.quantity)
  )
  SELECT jsonb_build_object(
    'server_now', now(),
    'emergency_minutes', v_settings.emergency_minutes,
    'in_charge', (SELECT jsonb_build_object('name', coalesce(u.full_name, u.name, 'Staff'), 'since', v_settings.in_charge_since,
        'is_me', u.id = auth.uid()) FROM public.users u WHERE u.id = v_settings.in_charge),
    'can', jsonb_build_object('manage', public.packing_floor_can('manage'), 'floor', public.packing_floor_can('floor'),
      'RGS', public.packing_floor_can('RGS'), '3PGS', public.packing_floor_can('3PGS')),
    'orders', coalesce((SELECT jsonb_agg(jsonb_build_object(
        'id', s.order_id, 'order_number', s.order_number, 'source', s.source_channel, 'priority', s.priority,
        'due_at', s.due_at, 'due_time_set', s.dispatch_due_at IS NOT NULL,
        'entered_at', s.entered_at, 'accepted_at', s.accepted_at,
        'closed_at', s.closed_at, 'closed_reason', s.closed_reason,
        'items', coalesce((SELECT jsonb_agg(l.line ORDER BY l.sort_name, l.id) FROM lines l WHERE l.order_id = s.order_id), '[]'::jsonb)
      ) ORDER BY s.closed_at IS NOT NULL, s.priority DESC, s.due_at NULLS LAST, s.entered_at) FROM shown s), '[]'::jsonb),
    'tables', coalesce((SELECT jsonb_agg(jsonb_build_object('code', t.code, 'label', t.label,
        'order_item_id', t.order_item_id, 'assigned_at', t.assigned_at) ORDER BY t.position) FROM public.packing_floor_tables t), '[]'::jsonb),
    'extra', coalesce((SELECT jsonb_agg(jsonb_build_object('id', e.id, 'product_id', e.product_id,
        'name', coalesce(nullif(btrim(p.short_name), ''), p.name), 'image_url', coalesce(p.image_url, p.hero_image_url),
        'quantity_left', e.quantity_left, 'quantity_built', e.quantity_built, 'location', e.location, 'built_at', e.built_at)
        ORDER BY e.built_at, e.id)
      FROM public.packing_floor_extra_stock e JOIN public.products p ON p.id = e.product_id WHERE e.quantity_left > 0), '[]'::jsonb),
    'today', coalesce((SELECT jsonb_agg(jsonb_build_object('name', d.name, 'made', d.made, 'sent', d.sent) ORDER BY d.name) FROM (
        SELECT p.name, sum(v.quantity) FILTER (WHERE v.action IN ('made', 'correct_made')) AS made,
          sum(v.quantity) FILTER (WHERE v.action = 'send') AS sent
        FROM public.packing_floor_events v JOIN public.products p ON p.id = v.product_id
        WHERE v.created_at >= v_today AND v.action IN ('made', 'correct_made', 'send') GROUP BY p.id, p.name) d), '[]'::jsonb)
  ) INTO v_result;
  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.packing_floor_board_v1() FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.packing_floor_board_v1() TO authenticated;

-- ---------------------------------------------------------------- change the wall
-- One door for every action, so permission, retries, locking and the record are the same for all of them.
CREATE FUNCTION public.packing_floor_command_v1(
  p_action text,
  p_idempotency_key uuid,
  p_order_id uuid DEFAULT NULL,
  p_order_item_id uuid DEFAULT NULL,
  p_args jsonb DEFAULT '{}'::jsonb
)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid := auth.uid();
  v_args jsonb := coalesce(p_args, '{}'::jsonb);
  v_store text := v_args->>'store';
  v_scope text;
  v_event public.packing_floor_events%ROWTYPE;
  v_order_id uuid := p_order_id;
  v_floor public.packing_floor_orders%ROWTYPE;
  v_line public.order_items%ROWTYPE;
  v_item public.packing_floor_items%ROWTYPE;
  v_request public.packing_floor_requests%ROWTYPE;
  v_extra public.packing_floor_extra_stock%ROWTYPE;
  v_qty numeric;
  v_logged numeric;
  v_surplus numeric := 0;
  v_stores text[];
  v_at timestamptz;
  v_closed boolean := false;
BEGIN
  v_scope := CASE
    WHEN p_action = 'store_reply' AND v_store IN ('RGS', '3PGS') THEN v_store
    WHEN p_action IN ('set_settings', 'correct_extra') THEN 'manage'
    ELSE 'floor' END;
  IF v_actor IS NULL OR NOT public.packing_floor_can(v_scope) THEN
    RAISE EXCEPTION 'PACKING_FLOOR_ROLE_REQUIRED' USING ERRCODE = '42501';
  END IF;
  IF p_idempotency_key IS NULL OR jsonb_typeof(v_args) <> 'object' THEN
    RAISE EXCEPTION 'PACKING_FLOOR_ARGUMENTS_INVALID' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('packing-floor:' || p_idempotency_key::text, 0));
  SELECT * INTO v_event FROM public.packing_floor_events WHERE idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF v_event.actor_id IS DISTINCT FROM v_actor OR v_event.action IS DISTINCT FROM p_action
       OR v_event.args IS DISTINCT FROM v_args OR v_event.order_item_id IS DISTINCT FROM p_order_item_id
       OR (p_order_id IS NOT NULL AND v_event.order_id IS DISTINCT FROM p_order_id) THEN
      RAISE EXCEPTION 'PACKING_FLOOR_IDEMPOTENCY_CONFLICT' USING ERRCODE = '23505';
    END IF;
    RETURN jsonb_build_object('already_applied', true);
  END IF;

  -- Quantities and times are checked once, here.
  IF v_args ? 'quantity' THEN
    BEGIN
      v_qty := (v_args->>'quantity')::numeric;
    EXCEPTION WHEN OTHERS THEN v_qty := NULL;
    END;
    IF v_qty IS NULL OR v_qty < 0 OR v_qty IN ('NaN'::numeric, 'Infinity'::numeric)
       OR (v_qty = 0 AND p_action NOT IN ('correct_made', 'correct_extra')) THEN
      RAISE EXCEPTION 'PACKING_FLOOR_QUANTITY_INVALID' USING ERRCODE = '22023';
    END IF;
  ELSIF p_action IN ('made', 'correct_made', 'send', 'use_extra', 'correct_extra') THEN
    RAISE EXCEPTION 'PACKING_FLOOR_QUANTITY_INVALID' USING ERRCODE = '22023';
  END IF;
  IF nullif(v_args->>'at', '') IS NOT NULL THEN
    BEGIN
      v_at := (v_args->>'at')::timestamptz;
    EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'PACKING_FLOOR_TIME_INVALID' USING ERRCODE = '22023';
    END;
    IF NOT isfinite(v_at) THEN
      RAISE EXCEPTION 'PACKING_FLOOR_TIME_INVALID' USING ERRCODE = '22023';
    END IF;
  END IF;

  -- Actions on the wall itself.
  IF p_action = 'take_charge' THEN
    UPDATE public.packing_floor_settings SET in_charge = v_actor, in_charge_since = now();

  ELSIF p_action = 'set_settings' THEN
    IF coalesce(v_args->>'emergency_minutes', '') !~ '^\d{1,4}$' OR (v_args->>'emergency_minutes')::int > 1440 THEN
      RAISE EXCEPTION 'PACKING_FLOOR_ARGUMENTS_INVALID' USING ERRCODE = '22023';
    END IF;
    UPDATE public.packing_floor_settings SET emergency_minutes = (v_args->>'emergency_minutes')::int;

  ELSIF p_action = 'correct_extra' THEN
    SELECT * INTO v_extra FROM public.packing_floor_extra_stock WHERE id::text = v_args->>'extra_id' FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'PACKING_FLOOR_EXTRA_NOT_FOUND' USING ERRCODE = 'P0002';
    END IF;
    IF v_qty > v_extra.quantity_built THEN
      RAISE EXCEPTION 'PACKING_FLOOR_QUANTITY_TOO_HIGH' USING ERRCODE = '22023';
    END IF;
    UPDATE public.packing_floor_extra_stock SET quantity_left = v_qty,
      location = CASE WHEN v_args ? 'location' THEN nullif(btrim(v_args->>'location'), '') ELSE location END
    WHERE id = v_extra.id;

  ELSIF p_action = 'add_order' THEN
    SELECT o.id INTO v_order_id FROM public.orders o
    WHERE upper(o.order_number) = upper(btrim(v_args->>'order_number'))
      AND lower(o.status) IN ('manufacturing', 'in_production', 'packing', 'assembled', 'packed_ready', 'cleared_for_dispatch')
      AND NOT o.is_waste AND NOT o.is_duplicate;
    IF v_order_id IS NULL THEN
      RAISE EXCEPTION 'PACKING_FLOOR_ORDER_NOT_IN_PRODUCTION' USING ERRCODE = 'P0002';
    END IF;
    INSERT INTO public.packing_floor_orders (order_id) VALUES (v_order_id) ON CONFLICT (order_id) DO NOTHING;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'PACKING_FLOOR_ORDER_ALREADY_ADDED' USING ERRCODE = '23505';
    END IF;

  ELSIF p_action = 'assign_table' AND p_order_item_id IS NULL THEN
    UPDATE public.packing_floor_tables SET order_item_id = NULL, assigned_at = NULL WHERE code = v_args->>'table';
    IF NOT FOUND THEN
      RAISE EXCEPTION 'PACKING_FLOOR_TABLE_NOT_FOUND' USING ERRCODE = 'P0002';
    END IF;

  ELSIF p_action IN ('accept', 'set_order', 'set_item', 'send_bom', 'store_reply', 'collect', 'made', 'correct_made',
      'send', 'use_extra', 'assign_table') THEN
    -- Actions on one slip. The slip row is locked first, so two phones cannot count the same work twice.
    IF p_action NOT IN ('accept', 'set_order') THEN
      SELECT * INTO v_line FROM public.order_items WHERE id = p_order_item_id;
      IF NOT FOUND OR (p_order_id IS NOT NULL AND v_line.order_id IS DISTINCT FROM p_order_id)
         OR NOT public.packing_floor_is_wall_line(v_line.task_type, v_line.notes, v_line.quantity) THEN
        RAISE EXCEPTION 'PACKING_FLOOR_ITEM_NOT_FOUND' USING ERRCODE = 'P0002';
      END IF;
      v_order_id := v_line.order_id;
    END IF;
    SELECT * INTO v_floor FROM public.packing_floor_orders WHERE order_id = v_order_id FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'PACKING_FLOOR_ORDER_NOT_FOUND' USING ERRCODE = 'P0002';
    END IF;
    IF v_floor.closed_at IS NOT NULL THEN
      RAISE EXCEPTION 'PACKING_FLOOR_ORDER_CLOSED' USING ERRCODE = '55000';
    END IF;

    IF p_action = 'set_order' THEN
      IF v_args ? 'source' AND coalesce(v_args->>'source', '') NOT IN ('d2c', 'corporate', 'wedding', 'b2b', 'outlet') THEN
        RAISE EXCEPTION 'PACKING_FLOOR_SOURCE_INVALID' USING ERRCODE = '22023';
      END IF;
      IF v_args ? 'priority' AND jsonb_typeof(v_args->'priority') <> 'boolean' THEN
        RAISE EXCEPTION 'PACKING_FLOOR_ARGUMENTS_INVALID' USING ERRCODE = '22023';
      END IF;
      UPDATE public.packing_floor_orders SET
        source_channel = coalesce(v_args->>'source', source_channel),
        priority = coalesce((v_args->>'priority')::boolean, priority),
        dispatch_due_at = CASE WHEN v_args ? 'at' THEN v_at ELSE dispatch_due_at END
      WHERE order_id = v_order_id;
    END IF;

    IF p_action NOT IN ('set_order', 'store_reply') THEN
      -- Starting any work on a slip means someone has seen it.
      UPDATE public.packing_floor_orders SET accepted_at = now(), accepted_by = v_actor
      WHERE order_id = v_order_id AND accepted_at IS NULL;
    END IF;

    IF p_order_item_id IS NOT NULL AND p_action NOT IN ('accept', 'set_order') THEN
      INSERT INTO public.packing_floor_items (order_item_id) VALUES (p_order_item_id) ON CONFLICT DO NOTHING;
      SELECT * INTO v_item FROM public.packing_floor_items WHERE order_item_id = p_order_item_id FOR UPDATE;
    END IF;

    IF p_action = 'set_item' THEN
      IF char_length(v_args->>'customisation') > 300 THEN
        RAISE EXCEPTION 'PACKING_FLOOR_ARGUMENTS_INVALID' USING ERRCODE = '22023';
      END IF;
      UPDATE public.packing_floor_items SET customisation = nullif(btrim(v_args->>'customisation'), '')
      WHERE order_item_id = p_order_item_id;

    ELSIF p_action = 'send_bom' THEN
      -- The product's bill of materials names the stores. Without one, both stores are asked.
      SELECT array_agg(DISTINCT s) INTO v_stores FROM (
        SELECT CASE WHEN b.source_store_code = '3PGS' OR b.source_department = 'third_party_goods_store' THEN '3PGS'
          WHEN b.source_store_code = 'FINISHED_GOODS' OR b.source_department = 'ready_goods_store' THEN 'RGS' END AS s
        FROM public.product_bom b WHERE b.product_id = v_line.product_id AND b.effective_from <= now()
          AND (b.effective_until IS NULL OR b.effective_until > now())) x WHERE s IS NOT NULL;
      v_stores := coalesce(v_stores, ARRAY['RGS', '3PGS']);
      IF v_store IS NOT NULL THEN
        IF v_store NOT IN ('RGS', '3PGS') THEN
          RAISE EXCEPTION 'PACKING_FLOOR_STORE_INVALID' USING ERRCODE = '22023';
        END IF;
        v_stores := ARRAY[v_store];
      END IF;
      -- Asking again is for material a store said it does not have.
      INSERT INTO public.packing_floor_requests (order_item_id, store, note)
      SELECT p_order_item_id, s, nullif(left(btrim(v_args->>'note'), 300), '') FROM unnest(v_stores) s
      ON CONFLICT (order_item_id, store) DO UPDATE SET status = 'requested', requested_at = now(),
        promised_at = NULL, ready_at = NULL, note = EXCLUDED.note
        WHERE public.packing_floor_requests.status = 'unavailable';
      IF NOT FOUND THEN
        RAISE EXCEPTION 'PACKING_FLOOR_BOM_ALREADY_SENT' USING ERRCODE = '55000';
      END IF;
      UPDATE public.packing_floor_items SET bom_sent_at = coalesce(bom_sent_at, now()) WHERE order_item_id = p_order_item_id;

    ELSIF p_action IN ('store_reply', 'collect') THEN
      SELECT * INTO v_request FROM public.packing_floor_requests
      WHERE order_item_id = p_order_item_id AND store = v_store FOR UPDATE;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'PACKING_FLOOR_REQUEST_NOT_FOUND' USING ERRCODE = 'P0002';
      END IF;
      IF v_request.status = 'collected' THEN
        RAISE EXCEPTION 'PACKING_FLOOR_ALREADY_COLLECTED' USING ERRCODE = '55000';
      END IF;
      IF p_action = 'collect' THEN
        IF v_request.status <> 'ready' THEN
          RAISE EXCEPTION 'PACKING_FLOOR_NOT_READY_AT_STORE' USING ERRCODE = '55000';
        END IF;
        UPDATE public.packing_floor_requests SET status = 'collected', collected_at = now()
        WHERE order_item_id = p_order_item_id AND store = v_store;
      ELSE
        IF coalesce(v_args->>'status', '') NOT IN ('ready', 'promised', 'unavailable') THEN
          RAISE EXCEPTION 'PACKING_FLOOR_STATUS_INVALID' USING ERRCODE = '22023';
        END IF;
        IF v_args->>'status' = 'promised' AND (v_at IS NULL OR v_at <= now()) THEN
          RAISE EXCEPTION 'PACKING_FLOOR_TIME_INVALID' USING ERRCODE = '22023';
        END IF;
        UPDATE public.packing_floor_requests SET status = v_args->>'status',
          promised_at = CASE WHEN v_args->>'status' = 'promised' THEN v_at ELSE promised_at END,
          ready_at = CASE WHEN v_args->>'status' = 'ready' THEN now() END,
          note = CASE WHEN v_args ? 'note' THEN nullif(left(btrim(v_args->>'note'), 300), '') ELSE note END
        WHERE order_item_id = p_order_item_id AND store = v_store;
      END IF;

    ELSIF p_action = 'made' THEN
      -- Anything above the order quantity is kept in sight as extra stock.
      v_logged := v_qty;
      v_surplus := greatest(v_item.made_qty + v_qty - greatest(v_line.quantity, v_item.made_qty), 0);
      UPDATE public.packing_floor_items SET made_qty = made_qty + v_qty - v_surplus WHERE order_item_id = p_order_item_id;
      IF v_surplus > 0 THEN
        IF v_line.product_id IS NULL THEN
          RAISE EXCEPTION 'PACKING_FLOOR_QUANTITY_TOO_HIGH' USING ERRCODE = '22023';
        END IF;
        INSERT INTO public.packing_floor_extra_stock (product_id, quantity_built, quantity_left, location)
        VALUES (v_line.product_id, v_surplus, v_surplus, nullif(left(btrim(v_args->>'location'), 80), ''));
      END IF;

    ELSIF p_action = 'correct_made' THEN
      IF v_qty > v_line.quantity OR v_qty < v_item.sent_qty THEN
        RAISE EXCEPTION 'PACKING_FLOOR_QUANTITY_TOO_HIGH' USING ERRCODE = '22023';
      END IF;
      v_logged := v_qty - v_item.made_qty;
      UPDATE public.packing_floor_items SET made_qty = v_qty WHERE order_item_id = p_order_item_id;

    ELSIF p_action = 'use_extra' THEN
      SELECT * INTO v_extra FROM public.packing_floor_extra_stock WHERE id::text = v_args->>'extra_id' FOR UPDATE;
      IF NOT FOUND OR v_extra.product_id IS DISTINCT FROM v_line.product_id THEN
        RAISE EXCEPTION 'PACKING_FLOOR_EXTRA_NOT_FOUND' USING ERRCODE = 'P0002';
      END IF;
      IF v_qty > v_extra.quantity_left OR v_item.made_qty + v_qty > v_line.quantity THEN
        RAISE EXCEPTION 'PACKING_FLOOR_QUANTITY_TOO_HIGH' USING ERRCODE = '22023';
      END IF;
      v_logged := v_qty;
      UPDATE public.packing_floor_extra_stock SET quantity_left = quantity_left - v_qty WHERE id = v_extra.id;
      UPDATE public.packing_floor_items SET made_qty = made_qty + v_qty WHERE order_item_id = p_order_item_id;

    ELSIF p_action = 'send' THEN
      IF v_item.sent_qty + v_qty > v_item.made_qty THEN
        RAISE EXCEPTION 'PACKING_FLOOR_QUANTITY_TOO_HIGH' USING ERRCODE = '22023';
      END IF;
      v_logged := v_qty;
      UPDATE public.packing_floor_items SET sent_qty = sent_qty + v_qty WHERE order_item_id = p_order_item_id;
      IF v_item.sent_qty + v_qty >= v_line.quantity THEN
        UPDATE public.packing_floor_tables SET order_item_id = NULL, assigned_at = NULL WHERE order_item_id = p_order_item_id;
      END IF;
      -- The slip is finished when every line has left the department.
      v_closed := NOT EXISTS (
        SELECT 1 FROM public.order_items i LEFT JOIN public.packing_floor_items w ON w.order_item_id = i.id
        WHERE i.order_id = v_order_id AND public.packing_floor_is_wall_line(i.task_type, i.notes, i.quantity)
          AND coalesce(w.sent_qty, 0) < i.quantity);
      IF v_closed THEN
        UPDATE public.packing_floor_orders SET closed_at = now(), closed_reason = 'completed' WHERE order_id = v_order_id;
      END IF;

    ELSIF p_action = 'assign_table' THEN
      UPDATE public.packing_floor_tables SET order_item_id = p_order_item_id, assigned_at = now() WHERE code = v_args->>'table';
      IF NOT FOUND THEN
        RAISE EXCEPTION 'PACKING_FLOOR_TABLE_NOT_FOUND' USING ERRCODE = 'P0002';
      END IF;
    END IF;

  ELSE
    RAISE EXCEPTION 'PACKING_FLOOR_ACTION_UNKNOWN' USING ERRCODE = '22023';
  END IF;

  INSERT INTO public.packing_floor_events (idempotency_key, actor_id, action, order_id, order_item_id, product_id, quantity, args)
  VALUES (p_idempotency_key, v_actor, p_action, v_order_id, p_order_item_id,
    coalesce(v_line.product_id, v_extra.product_id), v_logged, v_args);

  RETURN jsonb_build_object('already_applied', false, 'extra_quantity', v_surplus, 'order_completed', v_closed);
END;
$function$;
REVOKE ALL ON FUNCTION public.packing_floor_command_v1(text, uuid, uuid, uuid, jsonb) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.packing_floor_command_v1(text, uuid, uuid, uuid, jsonb) TO authenticated;

COMMIT;
