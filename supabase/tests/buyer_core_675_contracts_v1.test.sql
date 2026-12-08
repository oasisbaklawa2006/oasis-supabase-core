-- Static/ACL contract for migration 20261208100000_buyer_core_675_contracts_v1.
-- Fixture-free on purpose: it asserts shape, privileges, RLS and the preserved
-- pinned structure of existing checkout RPCs. Runtime behaviour was exercised on a
-- local Postgres 16 harness (see the PR description / Core #675).
begin;

select plan(40);

-- new buyer RPCs exist with the expected signatures
select has_function('public', 'buyer_notifications_v1', array['integer', 'timestamp with time zone'], 'buyer_notifications_v1 exists');
select has_function('public', 'mark_buyer_notification_read_v1', array['uuid'], 'mark_buyer_notification_read_v1 exists');
select has_function('public', 'customer_order_draft_expiry_v1', array[]::text[], 'draft expiry read RPC exists');
select has_function('public', 'customer_order_dispatch_instructions_v1', array[]::text[], 'dispatch instructions read RPC exists');
select has_function('public', 'buyer_support_messages_v1', array['uuid'], 'support thread read RPC exists');
select has_function('public', 'buyer_support_post_message_v1', array['uuid', 'text', 'text'], 'support thread append RPC exists');
select has_function('public', 'submit_customer_order_quoted_with_instructions_v1', array['text', 'text', 'date', 'text'], 'instructions wrapper exists');

-- existing pinned signatures are untouched
select has_function('public', 'submit_customer_order_quoted_v1', array['text', 'text', 'date'], 'quoted submit keeps its 3-argument signature');
select has_function('public', 'customer_checkout_quote_v1', array[]::text[], 'quote RPC keeps its signature');
select has_function('public', 'customer_order_status_v1', array[]::text[], 'order status RPC keeps its signature');
select has_function('public', 'get_customer_order_draft_v1', array[]::text[], 'draft read RPC keeps its signature');

-- buyer RPCs: SECURITY DEFINER, fixed search_path, no anon/PUBLIC, authenticated allowed
select ok(
  (select bool_and(p.prosecdef and exists (select 1 from unnest(coalesce(p.proconfig, '{}')) c where c like 'search_path=%'))
   from pg_proc p
   where p.pronamespace = 'public'::regnamespace
     and p.proname in ('buyer_notifications_v1', 'mark_buyer_notification_read_v1', 'customer_order_draft_expiry_v1',
                       'customer_order_dispatch_instructions_v1', 'buyer_support_messages_v1', 'buyer_support_post_message_v1',
                       'submit_customer_order_quoted_with_instructions_v1', 'customer_expire_stale_drafts_v1',
                       'customer_expire_stale_company_drafts_v1')),
  'new definer functions have a fixed search_path'
);
select ok(not has_function_privilege('anon', 'public.buyer_notifications_v1(integer,timestamp with time zone)', 'EXECUTE'), 'anon cannot read notifications');
select ok(not has_function_privilege('anon', 'public.mark_buyer_notification_read_v1(uuid)', 'EXECUTE'), 'anon cannot mark notifications read');
select ok(not has_function_privilege('anon', 'public.buyer_support_messages_v1(uuid)', 'EXECUTE'), 'anon cannot read support threads');
select ok(not has_function_privilege('anon', 'public.buyer_support_post_message_v1(uuid,text,text)', 'EXECUTE'), 'anon cannot post support messages');
select ok(not has_function_privilege('public', 'public.buyer_notifications_v1(integer,timestamp with time zone)', 'EXECUTE'), 'PUBLIC cannot read notifications');
select ok(has_function_privilege('authenticated', 'public.buyer_notifications_v1(integer,timestamp with time zone)', 'EXECUTE'), 'authenticated can read notifications');
select ok(has_function_privilege('authenticated', 'public.mark_buyer_notification_read_v1(uuid)', 'EXECUTE'), 'authenticated can mark notifications read');
select ok(has_function_privilege('authenticated', 'public.buyer_support_messages_v1(uuid)', 'EXECUTE'), 'authenticated can read support threads');
select ok(has_function_privilege('authenticated', 'public.buyer_support_post_message_v1(uuid,text,text)', 'EXECUTE'), 'authenticated can post support messages');
select ok(has_function_privilege('authenticated', 'public.submit_customer_order_quoted_with_instructions_v1(text,text,date,text)', 'EXECUTE'), 'authenticated can submit with instructions');
select ok(has_function_privilege('authenticated', 'public.submit_customer_order_quoted_v1(text,text,date)', 'EXECUTE'), 'authenticated keeps quoted submit');
select ok(not has_function_privilege('anon', 'public.submit_customer_order_quoted_v1(text,text,date)', 'EXECUTE'), 'anon still cannot submit');

-- expiry maintenance and TTL helpers are not buyer-callable
select ok(not has_function_privilege('authenticated', 'public.customer_expire_stale_drafts_v1()', 'EXECUTE'), 'authenticated cannot run the global draft expiry');
select ok(has_function_privilege('service_role', 'public.customer_expire_stale_drafts_v1()', 'EXECUTE'), 'service_role can run the global draft expiry');
select ok(not has_function_privilege('authenticated', 'public.customer_expire_stale_company_drafts_v1(uuid)', 'EXECUTE'), 'authenticated cannot expire arbitrary company drafts');
select ok(not has_function_privilege('authenticated', 'public.customer_draft_ttl_v1()', 'EXECUTE'), 'draft TTL helper is internal');
select ok(not has_function_privilege('authenticated', 'public.customer_checkout_quote_ttl_v1()', 'EXECUTE'), 'quote TTL helper is internal');

-- new tables: RLS on, no anon/authenticated writes
select ok((select relrowsecurity from pg_class where oid = 'public.customer_checkout_quote_issues'::regclass), 'quote issues table has RLS');
select ok((select relrowsecurity from pg_class where oid = 'public.order_dispatch_instructions'::regclass), 'dispatch instructions table has RLS');
select ok((select relrowsecurity from pg_class where oid = 'public.support_ticket_messages'::regclass), 'support messages table has RLS');
select ok(
  not has_table_privilege('authenticated', 'public.customer_checkout_quote_issues', 'SELECT')
  and not has_table_privilege('anon', 'public.customer_checkout_quote_issues', 'SELECT'),
  'quote issues are not directly readable by buyers'
);
select ok(
  not has_table_privilege('authenticated', 'public.support_ticket_messages', 'INSERT')
  and not has_table_privilege('authenticated', 'public.order_dispatch_instructions', 'INSERT'),
  'buyers cannot write support messages or dispatch instructions directly'
);

-- pinned structure of the quoted submit is preserved, with the new guards added
select ok(
  pg_get_functiondef('public.submit_customer_order_quoted_v1(text,text,date)'::regprocedure) like '%QUOTE_EXPIRED%'
  and pg_get_functiondef('public.submit_customer_order_quoted_v1(text,text,date)'::regprocedure) like '%DISPATCH_DATE_IN_PAST%'
  and pg_get_functiondef('public.submit_customer_order_quoted_v1(text,text,date)'::regprocedure) like '%DRAFT_EXPIRED%',
  'quoted submit enforces quote expiry, dispatch date and draft expiry'
);
select ok(
  position('pg_advisory_xact_lock(hashtextextended(''customer_checkout:''' in pg_get_functiondef('public.submit_customer_order_quoted_v1(text,text,date)'::regprocedure))
  < position('FOR UPDATE' in pg_get_functiondef('public.submit_customer_order_quoted_v1(text,text,date)'::regprocedure))
  and position('d.promoted_order_id=o.id' in pg_get_functiondef('public.submit_customer_order_quoted_v1(text,text,date)'::regprocedure)) > 0,
  'advisory lock still precedes the draft lock and replay is preserved'
);
select ok(
  position('IF EXISTS (SELECT 1 FROM public.orders o WHERE o.company_id=v_company_id' in pg_get_functiondef('public.submit_customer_order_quoted_v1(text,text,date)'::regprocedure))
  < position('DISPATCH_DATE_IN_PAST' in pg_get_functiondef('public.submit_customer_order_quoted_v1(text,text,date)'::regprocedure))
  and position('IF EXISTS (SELECT 1 FROM public.orders o WHERE o.company_id=v_company_id' in pg_get_functiondef('public.submit_customer_order_quoted_v1(text,text,date)'::regprocedure))
  < position('FOR UPDATE' in pg_get_functiondef('public.submit_customer_order_quoted_v1(text,text,date)'::regprocedure))
  and position('IF EXISTS (SELECT 1 FROM public.orders o WHERE o.company_id=v_company_id' in pg_get_functiondef('public.submit_customer_order_quoted_v1(text,text,date)'::regprocedure))
  < position('DRAFT_EXPIRED' in pg_get_functiondef('public.submit_customer_order_quoted_v1(text,text,date)'::regprocedure))
  and position('IF EXISTS (SELECT 1 FROM public.orders o WHERE o.company_id=v_company_id' in pg_get_functiondef('public.submit_customer_order_quoted_v1(text,text,date)'::regprocedure))
  < position('QUOTE_EXPIRED' in pg_get_functiondef('public.submit_customer_order_quoted_v1(text,text,date)'::regprocedure)),
  'replays are decided before the dispatch-date, active-draft lookup, draft-age and quote-expiry checks'
);

-- sweep takes the shared cart advisory lock before touching a draft
select ok(
  pg_get_functiondef('public.customer_expire_stale_company_drafts_v1(uuid)'::regprocedure) like '%pg_try_advisory_xact_lock%'
  and position('customer_draft:' in pg_get_functiondef('public.customer_expire_stale_company_drafts_v1(uuid)'::regprocedure))
  between 1 and position('for update' in pg_get_functiondef('public.customer_expire_stale_company_drafts_v1(uuid)'::regprocedure)),
  'draft expiry sweep try-locks the customer_draft advisory lock before the draft row lock'
);

-- timeline stages and quote payload
select ok(
  pg_get_functiondef('public.customer_order_status_v1()'::regprocedure) like '%''delivered''%'
  and pg_get_functiondef('public.customer_order_status_v1()'::regprocedure) like '%''closed''%'
  and pg_get_functiondef('public.customer_order_status_v1()'::regprocedure) like '%''cancelled''%'
  and pg_get_functiondef('public.customer_order_status_v1()'::regprocedure) like '%''rejected''%'
  and pg_get_functiondef('public.customer_order_status_v1()'::regprocedure) like '%''processing''%',
  'order status maps the four terminal stages and still falls back to processing'
);
select ok(
  pg_get_functiondef('public.customer_checkout_quote_v1()'::regprocedure) like '%expires_at%'
  and pg_get_functiondef('public.customer_checkout_quote_v1()'::regprocedure) like '%md5(v_quote::text)%',
  'quote returns expires_at and keeps the pre-expiry md5 fingerprint'
);

select * from finish();
rollback;
