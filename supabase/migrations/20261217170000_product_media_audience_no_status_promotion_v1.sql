-- Security fix for Core #726: approving a product_media row must never flip an
-- internal_only audience to consumer_catalogue. The status-transition promotion branch is removed.
-- Proof/label/quote/raw/draft/vendor media stays pinned to internal_only; every other audience
-- is exactly what the writer (or the column default) set. Status still gates anon reads.
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

CREATE OR REPLACE FUNCTION public.product_media_default_audience_v1()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_slot text;
BEGIN
  IF coalesce(lower(NEW.type), '') ~ '(proof|label|quote|raw|draft|vendor)' THEN
    NEW.audience := 'internal_only';
  END IF;
  IF NEW.slot_type IS NULL THEN
    SELECT c.slot_type INTO v_slot FROM public.product_media_classify_v1(NEW.status, NEW.type) c;
    NEW.slot_type := v_slot;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.product_media_default_audience_v1() FROM PUBLIC, anon, authenticated;
