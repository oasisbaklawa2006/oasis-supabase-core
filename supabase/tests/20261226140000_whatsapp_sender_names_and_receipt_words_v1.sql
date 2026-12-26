begin;
-- SQL contract for migration 20261226140000_whatsapp_sender_names_and_receipt_words_v1.sql
select plan(9);

insert into public.whatsapp_contacts (id, phone_number, customer_name) values
  ('c9140000-0000-4000-8000-000000000001', '919391400001', null),
  ('c9140000-0000-4000-8000-000000000002', '919391400002', 'Saved By Staff'),
  ('c9140000-0000-4000-8000-000000000003', '919391400003', null);

insert into public.whatsapp_inbound_messages (sender_phone, sender_name, message_body) values
  ('9391400001', ' Asha ', 'hello'), ('919391400002', 'Other Name', 'hello'), ('919391400003', '  ', 'hello');
select is((select customer_name::text from public.whatsapp_contacts where id = 'c9140000-0000-4000-8000-000000000001'),
  'Asha', 'a contact without a name takes the sender''s');
select is((select customer_name::text from public.whatsapp_contacts where id = 'c9140000-0000-4000-8000-000000000002'),
  'Saved By Staff', 'a saved name is never replaced');
select ok((select customer_name is null from public.whatsapp_contacts where id = 'c9140000-0000-4000-8000-000000000003'),
  'a blank name is ignored');
insert into public.whatsapp_inbound_messages (sender_phone, sender_name, message_body) values ('919391400001', 'Changed', 'again');
select is((select customer_name::text from public.whatsapp_contacts where id = 'c9140000-0000-4000-8000-000000000001'),
  'Asha', 'a later profile name does not overwrite the first');

select matches(public.whatsapp_core_c_safe_non_order_receipt('DISPATCH', 'DISPATCH', gen_random_uuid()),
  'received your delivery question and our dispatch team', 'a delivery question is called one');
select matches(public.whatsapp_core_c_safe_non_order_receipt('PAYMENT_ADVICE', 'FINANCE', gen_random_uuid()),
  'received your payment details and our finance team', 'so are payment details');
select matches(public.whatsapp_core_c_safe_non_order_receipt('SOMETHING_NEW', null, gen_random_uuid()),
  'received your message and our customer service team', 'an unknown type is just a message');
select is(public.wa6_infer_commercial_disclosure(
    public.whatsapp_core_c_safe_non_order_receipt(t, 'SALES', gen_random_uuid())), '{}'::text[], t || ' discloses nothing')
from unnest(array['ACCOUNT_QUERY', 'PAYMENT_ADVICE']) t;

select * from finish();
rollback;
