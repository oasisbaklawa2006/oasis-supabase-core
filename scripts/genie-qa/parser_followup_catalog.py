"""Fixed read-only catalog census, no OIDs or credential data."""
CATALOG = """SELECT jsonb_build_object(
'schema',(SELECT jsonb_build_array(nspname,pg_get_userbyid(nspowner),nspacl::text)
 FROM pg_namespace WHERE nspname='genie_qa_parser_budget'),
'types',(SELECT jsonb_agg(jsonb_build_array(typname,typtype,typcategory) ORDER BY typname)
 FROM pg_type t JOIN pg_namespace n ON n.oid=t.typnamespace WHERE n.nspname='genie_qa_parser_budget'),
'tables',(SELECT jsonb_agg(jsonb_build_object(
 'name',c.relname,'kind',c.relkind,'owner',pg_get_userbyid(c.relowner),
 'rls',c.relrowsecurity,'force_rls',c.relforcerowsecurity,'acl',c.relacl::text,
 'columns',(SELECT jsonb_agg(jsonb_build_array(a.attname,format_type(a.atttypid,a.atttypmod),a.attnotnull,
   pg_get_expr(d.adbin,d.adrelid),a.attacl::text) ORDER BY a.attnum)
   FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid=a.attrelid AND d.adnum=a.attnum
   WHERE a.attrelid=c.oid AND a.attnum>0 AND NOT a.attisdropped),
 'constraints',(SELECT jsonb_agg(jsonb_build_array(conname,contype,convalidated,pg_get_constraintdef(oid)) ORDER BY conname)
   FROM pg_constraint WHERE conrelid=c.oid AND contype<>'n'),
 'triggers',(SELECT jsonb_agg(jsonb_build_array(tgname,tgenabled,tgtype,tgattr::text,pg_get_triggerdef(oid)) ORDER BY tgname)
   FROM pg_trigger WHERE tgrelid=c.oid AND NOT tgisinternal),
 'indexes',(SELECT jsonb_agg(pg_get_indexdef(indexrelid) ORDER BY indexrelid::regclass::text)
   FROM pg_index WHERE indrelid=c.oid),
 'policies',(SELECT jsonb_agg(jsonb_build_array(policyname,permissive,roles,cmd,qual,with_check) ORDER BY policyname)
   FROM pg_policies WHERE schemaname=n.nspname AND tablename=c.relname)) ORDER BY c.relname)
 FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname='genie_qa_parser_budget' AND c.relkind IN ('r','p','v','m','f','S')),
'functions',(SELECT jsonb_agg(jsonb_build_array(n.nspname,p.proname,pg_get_function_identity_arguments(p.oid),
   pg_get_function_result(p.oid),pg_get_userbyid(p.proowner),p.prosecdef,p.proconfig,p.proacl::text,p.prosrc) ORDER BY n.nspname,p.proname,p.oid::regprocedure::text)
 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE n.nspname='genie_qa_parser_budget' OR (n.nspname='public' AND p.proname='genie_qa_reserve_parser_request_v1')),
'anon_usage',has_schema_privilege('anon','genie_qa_parser_budget','USAGE'),
'auth_usage',has_schema_privilege('authenticated','genie_qa_parser_budget','USAGE'),
'service_usage',has_schema_privilege('service_role','genie_qa_parser_budget','USAGE'),
'anon_rpc',has_function_privilege('anon','public.genie_qa_reserve_parser_request_v1(uuid,uuid,uuid,text,timestamptz)','EXECUTE'),
'auth_rpc',has_function_privilege('authenticated','public.genie_qa_reserve_parser_request_v1(uuid,uuid,uuid,text,timestamptz)','EXECUTE'),
'service_rpc',has_function_privilege('service_role','public.genie_qa_reserve_parser_request_v1(uuid,uuid,uuid,text,timestamptz)','EXECUTE')
)::text"""

# NOT NULL is captured through attnotnull. PG18 additionally represents those
# same constraints as contype=n; exclude that duplicate representation above so
# the same authority can be compared on QA PG17 and local PG18. CI uses PG17;
# PG16's deparser has a different representation and is not an apply baseline.
# The before hash also matches independent live QA SELECT-only readback.
# These source-candidate pins require independent review before hosted apply.
BEFORE_SHA = "c46ee3b2ea8c120d0eb7683b5a0fceb5c0cd889e149a73b0663d8a9641065b8a"
AFTER_SHA = "e7fcc6e056918c186b77a6ca73dd0d7fb28f10afd4779baef7300641aa22b155"


def validate(raw, phase):
    import hashlib
    from negative_http_transport import require
    require(phase in ('before', 'after'), 'QA_FOLLOWUP_CATALOG_PHASE')
    expected = BEFORE_SHA if phase == 'before' else AFTER_SHA
    require(hashlib.sha256(raw).hexdigest() == expected, 'QA_FOLLOWUP_CATALOG_DRIFT:' + phase)
    return expected
