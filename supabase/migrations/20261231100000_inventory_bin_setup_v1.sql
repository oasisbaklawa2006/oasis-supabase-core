-- Rack and bin setup for the stores.
--
-- Put-away already asks the receiver to scan the allocated bin, but nothing could create a bin.
-- These two functions add a rack's bins and switch a bin off or on. They move no stock.

CREATE FUNCTION public.add_b2b_inventory_bins(
  p_store_code text,
  p_zone_code text,
  p_rack_code text,
  p_shelves integer,
  p_bins_per_shelf integer,
  p_storage_class text DEFAULT 'ambient'
)
RETURNS SETOF public.b2b_inventory_bins
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid := auth.uid();
  v_zone text := upper(btrim(coalesce(p_zone_code, '')));
  v_rack text := upper(btrim(coalesce(p_rack_code, '')));
  v_prefix text;
BEGIN
  IF v_actor IS NULL
     OR public.can_manage_b2b_inventory(v_actor) IS NOT TRUE
     OR public.can_access_b2b_inventory_store(v_actor, p_store_code, 'manage') IS NOT TRUE THEN
    RAISE EXCEPTION 'Not authorised' USING ERRCODE = '42501';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.b2b_inventory_stores s WHERE s.store_code = p_store_code AND s.active) THEN
    RAISE EXCEPTION 'Store not found' USING ERRCODE = '22023';
  END IF;
  IF v_zone !~ '^[A-Z0-9]{1,6}$' OR v_rack !~ '^[A-Z0-9]{1,6}$' THEN
    RAISE EXCEPTION 'Zone and rack must be 1 to 6 letters or digits' USING ERRCODE = '22023';
  END IF;
  IF p_shelves IS NULL OR p_shelves NOT BETWEEN 1 AND 20
     OR p_bins_per_shelf IS NULL OR p_bins_per_shelf NOT BETWEEN 1 AND 20 THEN
    RAISE EXCEPTION 'Shelves and bins per shelf must each be 1 to 20' USING ERRCODE = '22023';
  END IF;

  -- The store is part of the label, so a bin in another store never passes the put-away scan.
  v_prefix := CASE p_store_code
    WHEN 'FINISHED_GOODS' THEN 'FG' WHEN '3PGS' THEN '3PG'
    WHEN 'PACKING_ASSEMBLY' THEN 'PA' WHEN 'B2B_RAW' THEN 'RAW' END;

  -- Adding a rack again, or with more shelves, creates only the bins that are missing.
  RETURN QUERY
  INSERT INTO public.b2b_inventory_bins (store_code, zone_code, rack_code, shelf_code, bin_code, storage_class)
  SELECT p_store_code, v_zone, v_rack, lpad(shelf::text, 2, '0'),
         concat_ws('-', v_prefix, v_zone, v_rack, lpad(shelf::text, 2, '0'), lpad(bin::text, 2, '0')),
         coalesce(p_storage_class, 'ambient')
  FROM generate_series(1, p_shelves) AS shelf, generate_series(1, p_bins_per_shelf) AS bin
  ON CONFLICT (store_code, bin_code) DO NOTHING
  RETURNING *;
END;
$function$;

CREATE FUNCTION public.set_b2b_inventory_bin_active(p_bin_id uuid, p_active boolean)
RETURNS public.b2b_inventory_bins
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_actor uuid := auth.uid();
  v_bin public.b2b_inventory_bins%ROWTYPE;
BEGIN
  IF v_actor IS NULL OR public.can_manage_b2b_inventory(v_actor) IS NOT TRUE THEN
    RAISE EXCEPTION 'Not authorised' USING ERRCODE = '42501';
  END IF;
  IF p_active IS NULL THEN
    RAISE EXCEPTION 'On or off is required' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_bin FROM public.b2b_inventory_bins b WHERE b.id = p_bin_id FOR UPDATE;
  IF NOT FOUND OR public.can_access_b2b_inventory_store(v_actor, v_bin.store_code, 'manage') IS NOT TRUE THEN
    RAISE EXCEPTION 'Not authorised' USING ERRCODE = '42501';
  END IF;
  IF NOT p_active AND EXISTS (
    SELECT 1 FROM public.b2b_inventory_putaway_tasks t
    WHERE t.bin_id = p_bin_id AND t.status <> 'completed'
  ) THEN
    RAISE EXCEPTION 'This bin still has put-away work waiting' USING ERRCODE = '55000';
  END IF;
  UPDATE public.b2b_inventory_bins b SET active = p_active WHERE b.id = p_bin_id RETURNING * INTO v_bin;
  RETURN v_bin;
END;
$function$;

REVOKE ALL ON FUNCTION public.add_b2b_inventory_bins(text, text, text, integer, integer, text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.add_b2b_inventory_bins(text, text, text, integer, integer, text) TO authenticated;
REVOKE ALL ON FUNCTION public.set_b2b_inventory_bin_active(uuid, boolean) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.set_b2b_inventory_bin_active(uuid, boolean) TO authenticated;
