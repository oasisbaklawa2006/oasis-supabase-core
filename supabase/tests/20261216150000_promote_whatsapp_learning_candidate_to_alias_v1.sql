-- Contract coverage for 20261216150000_promote_whatsapp_learning_candidate_to_alias_v1.
begin;
select plan(35);

select has_function('public', 'promote_whatsapp_learning_candidate_to_alias_v1', array['uuid','uuid','text'], 'promotion RPC exists');
select ok(not has_function_privilege('anon','public.promote_whatsapp_learning_candidate_to_alias_v1(uuid,uuid,text)','EXECUTE'), 'anon cannot promote');
select ok(not has_function_privilege('service_role','public.promote_whatsapp_learning_candidate_to_alias_v1(uuid,uuid,text)','EXECUTE'), 'service_role has no direct grant');
select ok(has_function_privilege('authenticated','public.promote_whatsapp_learning_candidate_to_alias_v1(uuid,uuid,text)','EXECUTE'), 'authenticated may call (gated inside)');
select ok((select p.prosecdef and p.proconfig = array['search_path=public, pg_temp'] from pg_proc p where p.oid = 'public.promote_whatsapp_learning_candidate_to_alias_v1(uuid,uuid,text)'::regprocedure), 'security definer with pinned search_path');

select set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
set local session_replication_role = replica;
insert into public.whatsapp_contacts(id, phone_number, customer_name) values
  ('a1100000-0000-4000-8000-000000000001', '919830000991', 'Alias Promotion Test');
insert into public.whatsapp_message_packets(id, contact_id, stitched_content, fragment_count, first_message_at, last_message_at, status) values
  ('a1100000-0000-4000-8000-000000000002', 'a1100000-0000-4000-8000-000000000001', '{"text":"x"}'::jsonb, 1, (now() at time zone 'UTC'), (now() at time zone 'UTC'), 'open');
insert into public.whatsapp_communication_cases(id, packet_id, case_type, status, source_channel, rule_version, accountable_team, accountability_status) values
  ('a1100000-0000-4000-8000-000000000003', 'a1100000-0000-4000-8000-000000000002', 'ENQUIRY', 'OPEN', 'WHATSAPP', 'packet-ai-b2b-v1', 'CUSTOMER_SERVICE', 'UNASSIGNED');
-- Real seeded roles are used so the permission path matches production. The grants are upserted defensively
-- inside this rolled-back transaction only.
insert into public.role_permission_grants(role_key, permission_key, effect) values
  ('admin', 'wa.intake.assign', 'allow'), ('support_executive', 'wa.intake.assign', 'allow')
on conflict (role_key, permission_key) do update set effect = excluded.effect;
insert into public.users(id, role, is_active) values
  ('a1100000-0000-4000-8000-000000000011', 'ADMIN', true),
  ('a1100000-0000-4000-8000-000000000012', 'ADMIN', false),
  ('a1100000-0000-4000-8000-000000000013', 'SUPPORT_EXECUTIVE', true),
  ('a1100000-0000-4000-8000-000000000014', 'ADMIN', true)
on conflict (id) do update set role = excluded.role, is_active = excluded.is_active, deleted_at = null;
insert into public.user_role_map(user_id, role_id)
select u.id, r.id from (values
  ('a1100000-0000-4000-8000-000000000011'::uuid, 'admin'),
  ('a1100000-0000-4000-8000-000000000012'::uuid, 'admin'),
  ('a1100000-0000-4000-8000-000000000013'::uuid, 'support_executive')
) u(id, role_key) join public.roles r on r.role_key = u.role_key
on conflict (user_id, role_id) do nothing;
-- User 14 is an active ADMIN deliberately left without any role granting wa.intake.assign.
delete from public.user_role_map where user_id = 'a1100000-0000-4000-8000-000000000014';
insert into public.products (id, name, category, sku, hsn_code, production_department, is_active) values
  ('a1100000-0000-4000-8000-0000000000b1','Promo Product A','sweets','TEST-PROMO-A','2106','fusion_sweets',true),
  ('a1100000-0000-4000-8000-0000000000b2','Promo Product B','sweets','TEST-PROMO-B','2106','fusion_sweets',true);
insert into public.whatsapp_learning_candidates(id, case_id, candidate_type, observed_value, proposed_mapping, evidence, inference_ruleset_version, correlation_key) values
  ('a1100000-0000-4000-8000-0000000000c1','a1100000-0000-4000-8000-000000000003','PRODUCT_ALIAS',' Promo  Kaju Katli ','{"hint":"a"}'::jsonb,'{"msg":"a"}'::jsonb,'v1','learning:promo-1'),
  ('a1100000-0000-4000-8000-0000000000c2','a1100000-0000-4000-8000-000000000003','CUSTOMER_ALIAS','Promo Customer','{"hint":"b"}'::jsonb,'{"msg":"b"}'::jsonb,'v1','learning:promo-2'),
  ('a1100000-0000-4000-8000-0000000000c3','a1100000-0000-4000-8000-000000000003','PRODUCT_ALIAS','Promo Rejected','{"hint":"c"}'::jsonb,'{"msg":"c"}'::jsonb,'v1','learning:promo-3'),
  ('a1100000-0000-4000-8000-0000000000c4','a1100000-0000-4000-8000-000000000003','PRODUCT_ALIAS','Promo Collision','{"hint":"d"}'::jsonb,'{"msg":"d"}'::jsonb,'v1','learning:promo-4');
update public.whatsapp_learning_candidates
  set status = 'REJECTED', reviewed_by = 'a1100000-0000-4000-8000-000000000011', reviewed_at = now(), review_reason = 'not a real alias'
  where id = 'a1100000-0000-4000-8000-0000000000c3';
insert into public.product_aliases (alias_text, canonical_name, product_id)
  values ('promo collision', 'Promo Product B', 'a1100000-0000-4000-8000-0000000000b2');
set local session_replication_role = origin;

-- Fail closed for every caller who is not active ADMIN/SUPER_ADMIN staff holding wa.intake.assign.
set local request.jwt.claim.sub = '';
select throws_ok($$select public.promote_whatsapp_learning_candidate_to_alias_v1('a1100000-0000-4000-8000-0000000000c1','a1100000-0000-4000-8000-0000000000b1','verified with ops')$$,
  '42501', 'LEARNING_ALIAS_PROMOTION_FORBIDDEN', 'unauthenticated caller rejected');
set local request.jwt.claim.sub = 'a1100000-0000-4000-8000-000000000012';
select throws_ok($$select public.promote_whatsapp_learning_candidate_to_alias_v1('a1100000-0000-4000-8000-0000000000c1','a1100000-0000-4000-8000-0000000000b1','verified with ops')$$,
  '42501', 'LEARNING_ALIAS_PROMOTION_FORBIDDEN', 'deactivated admin rejected');
set local request.jwt.claim.sub = 'a1100000-0000-4000-8000-000000000013';
select throws_ok($$select public.promote_whatsapp_learning_candidate_to_alias_v1('a1100000-0000-4000-8000-0000000000c1','a1100000-0000-4000-8000-0000000000b1','verified with ops')$$,
  '42501', 'LEARNING_ALIAS_PROMOTION_FORBIDDEN', 'active staff holding wa.intake.assign but not ADMIN rejected');
select is((select status from public.whatsapp_learning_candidates where id = 'a1100000-0000-4000-8000-0000000000c1'),
  'PENDING_REVIEW', 'rejected callers leave candidate pending');

-- The wa.intake.assign requirement fails closed on its own: active ADMIN staff without the permission.
set local request.jwt.claim.sub = 'a1100000-0000-4000-8000-000000000014';
select ok(public.is_internal_staff(auth.uid()) and public.get_user_role(auth.uid()) = 'ADMIN', 'precondition: caller is active ADMIN staff');
select ok(not public.has_whatsapp_permission('wa.intake.assign'), 'precondition: caller lacks wa.intake.assign');
select throws_ok($$select public.promote_whatsapp_learning_candidate_to_alias_v1('a1100000-0000-4000-8000-0000000000c1','a1100000-0000-4000-8000-0000000000b1','verified with ops')$$,
  '42501', 'LEARNING_ALIAS_PROMOTION_FORBIDDEN', 'active ADMIN without wa.intake.assign rejected');
select ok((select status = 'PENDING_REVIEW' and promoted_object_id is null from public.whatsapp_learning_candidates where id = 'a1100000-0000-4000-8000-0000000000c1')
  and (select count(*) = 1 from public.product_aliases)
  and (select count(*) = 0 from public.product_alias_write_audit)
  and (select count(*) = 0 from public.whatsapp_case_events where correlation_key like 'learning-promoted:%'), 'permission rejection changes no alias, candidate, audit or event rows');

-- Authorized caller: input and state validation.
set local request.jwt.claim.sub = 'a1100000-0000-4000-8000-000000000011';
select ok(public.is_internal_staff(auth.uid()), 'precondition: authorized caller is active internal staff');
select ok(public.has_whatsapp_permission('wa.intake.assign'), 'precondition: authorized caller holds wa.intake.assign');
select is(public.get_user_role(auth.uid()), 'ADMIN', 'precondition: authorized caller role is ADMIN');
select throws_ok($$select public.promote_whatsapp_learning_candidate_to_alias_v1('a1100000-0000-4000-8000-0000000000c1','a1100000-0000-4000-8000-0000000000b1','no')$$,
  '22023', 'LEARNING_ALIAS_PROMOTION_REASON_REQUIRED', 'short reason rejected');
select throws_ok($$select public.promote_whatsapp_learning_candidate_to_alias_v1('a1100000-0000-4000-8000-0000000000c1',null,'verified with ops')$$,
  '22023', 'LEARNING_ALIAS_PROMOTION_INVALID', 'null product rejected');
select throws_ok($$select public.promote_whatsapp_learning_candidate_to_alias_v1(gen_random_uuid(),'a1100000-0000-4000-8000-0000000000b1','verified with ops')$$,
  'P0002', 'LEARNING_CANDIDATE_NOT_FOUND', 'unknown candidate rejected');
select throws_ok($$select public.promote_whatsapp_learning_candidate_to_alias_v1('a1100000-0000-4000-8000-0000000000c2','a1100000-0000-4000-8000-0000000000b1','verified with ops')$$,
  '22023', 'LEARNING_CANDIDATE_NOT_PRODUCT_ALIAS', 'non product-alias candidate rejected');
select throws_ok($$select public.promote_whatsapp_learning_candidate_to_alias_v1('a1100000-0000-4000-8000-0000000000c3','a1100000-0000-4000-8000-0000000000b1','verified with ops')$$,
  '55000', 'LEARNING_CANDIDATE_NOT_PENDING', 'rejected candidate cannot be promoted');
select throws_ok($$select public.promote_whatsapp_learning_candidate_to_alias_v1('a1100000-0000-4000-8000-0000000000c1','a1100000-0000-4000-8000-0000000000ff','verified with ops')$$,
  'P0002', 'PRODUCT_NOT_FOUND', 'unknown product rejected by the governed alias writer');
select throws_ok($$select public.promote_whatsapp_learning_candidate_to_alias_v1('a1100000-0000-4000-8000-0000000000c4','a1100000-0000-4000-8000-0000000000b1','verified with ops')$$,
  '23505', 'PRODUCT_ALIAS_COLLISION', 'alias already owned by another product is refused');
select ok((select status = 'PENDING_REVIEW' from public.whatsapp_learning_candidates where id = 'a1100000-0000-4000-8000-0000000000c4')
  and (select count(*) = 1 from public.product_aliases), 'refused promotions change nothing');

-- Success path.
create temp table promo_first on commit drop as
  select public.promote_whatsapp_learning_candidate_to_alias_v1('a1100000-0000-4000-8000-0000000000c1','a1100000-0000-4000-8000-0000000000b1','verified with ops') as j;
select is((select (j->>'replayed')::boolean from promo_first), false, 'first promotion is not a replay');
select is((select j->'alias'->>'alias_text' from promo_first), 'Promo Kaju Katli', 'alias text is normalised by the governed writer');
select ok((select c.status = 'APPROVED' and c.promoted_object_type = 'product_alias'
    and c.promoted_object_id = (select (j->'alias'->>'id')::uuid from promo_first)
    and c.reviewed_by = 'a1100000-0000-4000-8000-000000000011' and c.review_reason = 'verified with ops'
  from public.whatsapp_learning_candidates c where c.id = 'a1100000-0000-4000-8000-0000000000c1'), 'candidate approved with the promoted alias reference');
select is((select count(*) from public.product_aliases where alias_text = 'Promo Kaju Katli' and product_id = 'a1100000-0000-4000-8000-0000000000b1'), 1::bigint, 'alias row created for the named product');
select is((select count(*) from public.product_alias_write_audit where actor_id = 'a1100000-0000-4000-8000-000000000011'), 1::bigint, 'alias write audited once');
select is((select count(*) from public.whatsapp_case_events where correlation_key = 'learning-promoted:a1100000-0000-4000-8000-0000000000c1'), 1::bigint, 'case event recorded once');
select ok((select not (metadata ? 'canonical_object_created') and metadata->>'promoted_object_type' = 'product_alias' from public.whatsapp_case_events where correlation_key = 'learning-promoted:a1100000-0000-4000-8000-0000000000c1'), 'case event does not claim alias creation and keeps the alias reference');

-- Idempotent replay and conflicting replay.
create temp table promo_replay on commit drop as
  select public.promote_whatsapp_learning_candidate_to_alias_v1('a1100000-0000-4000-8000-0000000000c1','a1100000-0000-4000-8000-0000000000b1','verified with ops again') as j;
select is((select (j->>'replayed')::boolean from promo_replay), true, 'replay is flagged');
select is((select j->'alias'->>'id' from promo_replay), (select j->'alias'->>'id' from promo_first), 'replay returns the same alias');
select ok((select count(*) = 1 from public.product_aliases where alias_text = 'Promo Kaju Katli')
  and (select count(*) = 1 from public.product_alias_write_audit where actor_id = 'a1100000-0000-4000-8000-000000000011')
  and (select count(*) = 1 from public.whatsapp_case_events where correlation_key = 'learning-promoted:a1100000-0000-4000-8000-0000000000c1'), 'replay writes nothing more');
select throws_ok($$select public.promote_whatsapp_learning_candidate_to_alias_v1('a1100000-0000-4000-8000-0000000000c1','a1100000-0000-4000-8000-0000000000b2','verified with ops')$$,
  '23505', 'LEARNING_CANDIDATE_ALREADY_PROMOTED', 'replay naming a different product is refused');

select * from finish();
rollback;
