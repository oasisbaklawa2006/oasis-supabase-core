\set ON_ERROR_STOP on
CREATE FUNCTION fixture.commit(n integer) RETURNS jsonb LANGUAGE sql SECURITY INVOKER AS $$
 SELECT public.wa18_provider_commit_candidate(fixture.key(n),fixture.payload(n),fixture.digest(fixture.raw(n)),fixture.raw(n))
$$;
-- Tests are explicit SQL assertions. Failure aborts the disposable job.
DO $$ BEGIN
 IF has_function_privilege('anon','public.wa18_provider_commit_candidate(text,jsonb,text,text)','EXECUTE')
 OR has_function_privilege('authenticated','public.wa18_provider_commit_candidate(text,jsonb,text,text)','EXECUTE')
 OR has_function_privilege('anon','public.wa18_provider_readback_candidate(text)','EXECUTE')
 OR has_function_privilege('authenticated','public.wa18_provider_readback_candidate(text)','EXECUTE')
 OR has_table_privilege('service_role','public.wa18_provider_receipt_links','INSERT')
 OR has_table_privilege('service_role','public.wa18_provider_receipt_links','SELECT')
 OR has_function_privilege('service_role','public.wa18_provider_insert_candidate(uuid,text,text,jsonb,uuid,uuid)','EXECUTE')
 OR has_function_privilege('authenticated','public.wa18_provider_insert_candidate(uuid,text,text,jsonb,uuid,uuid)','EXECUTE')
 OR has_function_privilege('anon','public.wa18_provider_insert_candidate(uuid,text,text,jsonb,uuid,uuid)','EXECUTE')
 OR pg_has_role('service_role','ob_wa18_provider_writer_candidate','MEMBER')
 OR has_table_privilege('ob_wa18_provider_writer_candidate','public.operational_scan_records','SELECT')
 OR has_table_privilege('ob_wa18_provider_writer_candidate','public.operational_scan_records','UPDATE')
 OR has_table_privilege('ob_wa18_provider_writer_candidate','public.operational_scan_records','DELETE')
 OR has_schema_privilege('ob_wa18_provider_writer_candidate','public','CREATE')
 OR EXISTS (SELECT 1 FROM pg_roles WHERE rolname='ob_wa18_provider_writer_candidate' AND rolcanlogin)
 THEN
   RAISE EXCEPTION 'provider privilege boundary failed';
 END IF;
END $$;
DO $$ BEGIN
 IF fixture.digest(fixture.raw(1)) <> '62a43574194f8b478227e5d921a83c517cfc58c5a196b15c9856395e4049bd27' OR fixture.raw(1)::jsonb <> jsonb_build_object('idempotency_key',fixture.key(1),'payload',fixture.payload(1))
 THEN RAISE EXCEPTION 'wire vector drift'; END IF;
END $$;
SET ROLE service_role;
DO $$ DECLARE a jsonb; b jsonb; BEGIN
 IF public.wa18_provider_readback_candidate(fixture.key(1))->>'kind' IS DISTINCT FROM 'missing' THEN RAISE EXCEPTION 'premature receipt'; END IF;
 a:=fixture.commit(1);
 IF a->>'kind' IS DISTINCT FROM 'committed' OR a->'receipt'->>'ingest_sha256' IS DISTINCT FROM fixture.digest(fixture.raw(1)) THEN RAISE EXCEPTION 'commit proof missing'; END IF;
 b:=public.wa18_provider_readback_candidate(fixture.key(1));
 IF a IS DISTINCT FROM b OR fixture.commit(1) IS DISTINCT FROM a THEN RAISE EXCEPTION 'unstable receipt'; END IF;
 BEGIN
  PERFORM public.wa18_provider_commit_candidate(fixture.key(1),fixture.payload(1),fixture.digest(fixture.raw(1)||' '),fixture.raw(1)||' ');
  RAISE EXCEPTION 'conflicting raw digest accepted';
 EXCEPTION WHEN unique_violation THEN NULL; END;
 BEGIN
  PERFORM public.wa18_provider_commit_candidate(fixture.key(2),fixture.payload(2),repeat('0',64),fixture.raw(2));
  RAISE EXCEPTION 'incorrect digest accepted';
 EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
 BEGIN PERFORM fixture.commit(9); RAISE EXCEPTION 'claimless write accepted';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 BEGIN
  INSERT INTO public.operational_scan_records(id,entity_type,entity_id,order_id,scan_source,metadata)
  VALUES(gen_random_uuid(),'order',fixture.order_id(2),fixture.order_id(2),'WA18_CENTRAL_PROVIDER_V1','{"authority":"WA18_CENTRAL_PROVIDER_V1"}');
  RAISE EXCEPTION 'forged provider marker accepted';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 BEGIN
  INSERT INTO public.operational_scan_records(id,entity_type,order_id,idempotency_key,scan_source)
   VALUES(gen_random_uuid(),'order',fixture.order_id(1),upper(fixture.key(1)),'legacy');
  RAISE EXCEPTION 'provider key alias accepted';
 EXCEPTION WHEN unique_violation THEN NULL; END;
 BEGIN UPDATE public.operational_scan_records SET scan_source='forged' WHERE idempotency_key=fixture.key(1);
  RAISE EXCEPTION 'provider evidence mutable';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;
RESET ROLE;
INSERT INTO public.operational_scan_records(id,entity_type,order_id,idempotency_key,scan_source)
 VALUES(gen_random_uuid(),'order',fixture.order_id(1),'legacy-unrelated','legacy');
SET ROLE service_role;
DO $$ BEGIN
 BEGIN
  UPDATE public.operational_scan_records SET idempotency_key=upper(fixture.key(1)) WHERE idempotency_key='legacy-unrelated';
  RAISE EXCEPTION 'legacy update collision accepted';
 EXCEPTION WHEN unique_violation THEN NULL; END;
END $$;
RESET ROLE;
BEGIN ISOLATION LEVEL REPEATABLE READ;
SET LOCAL ROLE service_role;
DO $$ BEGIN
 BEGIN PERFORM fixture.commit(4); RAISE EXCEPTION 'fixed-snapshot provider allowed';
 EXCEPTION WHEN serialization_failure THEN NULL; END;
 BEGIN
  INSERT INTO public.operational_scan_records(id,entity_type,order_id,idempotency_key,scan_source)
   VALUES(gen_random_uuid(),'order',fixture.order_id(4),upper(fixture.key(4)),'legacy');
  RAISE EXCEPTION 'fixed-snapshot alias allowed';
 EXCEPTION WHEN serialization_failure THEN NULL; END;
END $$;
ROLLBACK;
UPDATE public.orders SET status='confirmed' WHERE id=fixture.order_id(2);
UPDATE public.ols_scan_history SET result='red' WHERE id=public.trace_scan_history_id_v1(fixture.key(3));
SET ROLE service_role;
DO $$ BEGIN
 BEGIN PERFORM fixture.commit(2); RAISE EXCEPTION 'ineligible order accepted';
 EXCEPTION WHEN object_not_in_prerequisite_state THEN NULL; END;
 BEGIN PERFORM fixture.commit(3); RAISE EXCEPTION 'red history accepted';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;
RESET ROLE;
UPDATE public.users SET is_active=false;
SET ROLE service_role;
DO $$ BEGIN
 BEGIN PERFORM fixture.commit(4); RAISE EXCEPTION 'inactive actor accepted';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;
RESET ROLE;
UPDATE public.users SET is_active=true;
UPDATE auth.sessions SET not_after=now()-interval '1 hour';
SET ROLE service_role;
DO $$ BEGIN
 BEGIN PERFORM fixture.commit(4); RAISE EXCEPTION 'expired session accepted';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;
RESET ROLE;
UPDATE auth.sessions SET not_after=now()+interval '1 hour';
INSERT INTO public.operational_scan_records(id,entity_type,order_id,idempotency_key,scan_source)
 VALUES(gen_random_uuid(),'order',fixture.order_id(5),upper(fixture.key(5)),'legacy');
SET ROLE service_role;
DO $$ BEGIN
 BEGIN PERFORM fixture.commit(5); RAISE EXCEPTION 'legacy alias adopted';
 EXCEPTION WHEN unique_violation THEN NULL; END;
END $$;
RESET ROLE;
BEGIN;
SET LOCAL ROLE service_role;
SELECT fixture.commit(6);
ROLLBACK;
SET ROLE service_role;
DO $$ BEGIN
 IF public.wa18_provider_readback_candidate(fixture.key(6))->>'kind' IS DISTINCT FROM 'missing' THEN RAISE EXCEPTION 'rollback left receipt'; END IF;
END $$;
RESET ROLE;
DO $$ BEGIN
 IF (SELECT count(*) FROM public.wa18_provider_receipt_links)<>1
 OR (SELECT count(*) FROM public.operational_scan_records WHERE scan_source='WA18_CENTRAL_PROVIDER_V1')<>1
 OR EXISTS (SELECT 1 FROM public.ols_central_scan_submissions WHERE status<>'ready_to_submit')
 THEN RAISE EXCEPTION 'unexpected business effect'; END IF;
END $$;
\echo WA18_PROVIDER_FIXTURE_SQL_PASS
