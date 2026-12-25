-- Contract for migrations 20261224100000 and 20261224100100: staff can answer a buyer's support request, and the
-- Buyers app inbox gets rows for real events only.
begin;
select plan(24);
create function pg_temp.id(n int) returns uuid language sql immutable as $$ select ('d1000000-0000-4000-8000-0000000000' || lpad(n::text, 2, '0'))::uuid $$;
create function pg_temp.act_as(n int) returns void language sql as $$
  select set_config('request.jwt.claims', json_build_object('sub', pg_temp.id(n), 'role', 'authenticated')::text, true);
  select set_config('request.jwt.claim.sub', pg_temp.id(n)::text, true) $$;
grant execute on all functions in schema pg_temp to authenticated;

set local session_replication_role = replica;
insert into auth.users (id, email) select pg_temp.id(n), 'inbox-' || n || '@example.invalid' from generate_series(1, 5) n;
insert into public.companies (id, business_name, status) values (pg_temp.id(50), 'Inbox Co', 'active'), (pg_temp.id(51), 'Other Co', 'active');
insert into public.users (id, email, role, is_active) values (pg_temp.id(1), 'inbox-1@example.invalid', 'SUPPORT_EXECUTIVE', true),
  (pg_temp.id(2), 'inbox-2@example.invalid', 'PACKING_SUPERVISOR', true);
insert into public.profiles (id, company_id, role, is_approved, status, full_name) values
  (pg_temp.id(1), null, 'SUPPORT_EXECUTIVE', true, 'approved', 'Asha Support'),
  (pg_temp.id(3), pg_temp.id(50), 'b2b_buyer', true, 'approved', 'Buyer One'),
  (pg_temp.id(4), pg_temp.id(50), 'b2b_buyer', false, 'pending', 'Buyer Waiting'),
  (pg_temp.id(5), pg_temp.id(51), 'b2b_buyer', true, 'approved', 'Other Buyer');
insert into public.support_tickets (id, order_id, issue_type, description, status, company_id, created_by, user_id)
  values (pg_temp.id(60), pg_temp.id(70)::text, 'other', 'Where is my order?', 'open', pg_temp.id(50), pg_temp.id(3), pg_temp.id(3));
insert into public.orders (id, company_id, status, order_origin, order_number, tracking_token, is_waste) values
  (pg_temp.id(70), pg_temp.id(50), 'submitted', 'MANUAL', 'SO-INBOX-1', 'inbox-token-1', false),
  (pg_temp.id(71), pg_temp.id(50), 'submitted', 'LEGACY_ERP', 'SO-INBOX-2', 'inbox-token-2', false),
  (pg_temp.id(72), pg_temp.id(50), 'submitted', 'MANUAL', 'SO-INBOX-3', 'inbox-token-3', true);
set local session_replication_role = default;

select ok(not has_function_privilege('anon', 'public.staff_support_post_message_v1(uuid,text,text)', 'EXECUTE'), 'anon cannot reply');
select ok(not has_function_privilege('authenticated', 'public.add_buyer_inbox_message_v1(uuid,text,text)', 'EXECUTE'), 'nobody can write inbox rows directly');

set local role authenticated;
select pg_temp.act_as(3);
select lives_ok($$ select * from public.buyer_support_post_message_v1(pg_temp.id(60), 'Any news?', 'buyer-key-1') $$, 'the buyer asks');
select throws_ok($$ select * from public.staff_support_post_message_v1(pg_temp.id(60), 'x', 'k') $$, '42501', 'SUPPORT_STAFF_REQUIRED', 'a buyer cannot reply as staff');
select pg_temp.act_as(2);
select throws_ok($$ select * from public.staff_support_messages_v1(pg_temp.id(60)) $$, '42501', 'SUPPORT_STAFF_REQUIRED', 'packing staff cannot read support threads here');
select pg_temp.act_as(1);
select is((select last_author_kind from public.staff_support_waiting_v1() where ticket_id = pg_temp.id(60)), 'buyer', 'the queue shows the customer is waiting');
select is((select is_duplicate_submission from public.staff_support_post_message_v1(pg_temp.id(60), ' It leaves today. ', 'staff-key-1')), false, 'staff reply is saved');
select is((select is_duplicate_submission from public.staff_support_post_message_v1(pg_temp.id(60), 'It leaves today.', 'staff-key-1')), true, 'a retry is not a second reply');
select throws_ok($$ select * from public.staff_support_post_message_v1(pg_temp.id(60), 'Different', 'staff-key-1') $$, 'P0001', 'SUPPORT_MESSAGE_IDEMPOTENCY_CONFLICT', 'a key cannot carry another text');
select throws_ok($$ select * from public.staff_support_post_message_v1(pg_temp.id(60), '   ', 'staff-key-2') $$, '22023', 'SUPPORT_MESSAGE_INVALID', 'an empty reply is refused');
select throws_ok($$ select * from public.staff_support_post_message_v1(pg_temp.id(99), 'x', 'staff-key-2') $$, 'P0002', 'SUPPORT_TICKET_NOT_FOUND', 'an unknown ticket is refused');
select is((select string_agg(author_kind || ':' || author_name || ':' || body, '|') from public.staff_support_messages_v1(pg_temp.id(60))),
  'buyer:Buyer One:Any news?|staff:Asha Support:It leaves today.', 'staff read the whole conversation in order');
select pg_temp.act_as(3);
select is((select count(*)::int from public.buyer_support_messages_v1(pg_temp.id(60))), 2, 'the buyer reads the reply');
select is((select string_agg(notification_type, ',') from public.buyer_notifications_v1(50, null)), 'support_reply', 'one inbox row, for the reply only');
reset role;
select ok((select sla_first_response_at is not null from public.support_tickets where id = pg_temp.id(60)), 'the first response time is recorded');

update public.orders set status = 'in_production' where id = pg_temp.id(70);
update public.orders set status = 'manufacturing' where id = pg_temp.id(70);
update public.orders set status = 'in_production' where id in (pg_temp.id(71), pg_temp.id(72));
select is((select string_agg(message, '|') from public.notifications where company_id = pg_temp.id(50) and type like 'order%'),
  'Order SO-INBOX-1 is now in production.', 'one row per customer stage; historical and waste orders are silent');
select is((select count(*)::int from public.notifications where user_id in (pg_temp.id(4), pg_temp.id(5)) or (user_id is null and company_id = pg_temp.id(50))), 0,
  'unapproved buyers, other companies and shared rows get nothing');
update public.support_tickets set status = 'resolved' where id = pg_temp.id(60);
update public.support_tickets set status = 'closed' where id = pg_temp.id(60);
select is((select count(*)::int from public.notifications where company_id = pg_temp.id(50) and type = 'support_closed'), 1, 'closing tells the buyer once');

set local role authenticated;
select pg_temp.act_as(1);
select throws_ok($$ select * from public.staff_support_post_message_v1(pg_temp.id(60), 'Late', 'staff-key-3') $$, '22023', 'SUPPORT_TICKET_CLOSED', 'a closed ticket takes no reply');
select is((select is_duplicate_submission from public.staff_support_post_message_v1(pg_temp.id(60), 'It leaves today.', 'staff-key-1')), true, 'a retry still succeeds after closing');
select is((select count(*)::int from public.staff_support_waiting_v1() where ticket_id = pg_temp.id(60)), 0, 'a closed ticket is not waiting');
reset role;

-- An inbox failure must not stop the order.
alter table public.notifications add constraint inbox_test_block check (type <> 'order_dispatched');
select lives_ok($$ update public.orders set status = 'cancelled' where id = pg_temp.id(70) $$, 'an order moves');
select is((select message from public.notifications where type = 'order_cancelled' and company_id = pg_temp.id(50)), 'Order SO-INBOX-1 has been cancelled.', 'cancellation is told');
alter table public.notifications drop constraint inbox_test_block;
alter table public.notifications add constraint inbox_test_block check (type <> 'order_rejected');
update public.orders set status = 'rejected' where id = pg_temp.id(70);
select is((select status from public.orders where id = pg_temp.id(70)), 'rejected', 'a failed inbox row does not undo the status');
select * from finish();
rollback;
