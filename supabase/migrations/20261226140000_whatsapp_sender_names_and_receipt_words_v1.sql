-- Show who is writing, and answer delivery questions in plain words.
--
-- WhatsApp sends the sender's profile name with each message. It is stored on the message but never on the contact, so
-- nearly every conversation in Central is headed "Unknown". The contact now takes the name when it has none. A name
-- that is already there is never replaced. The profile name is for display only: customer matching does not read it.
--
-- The automatic receipt put the internal case type into the sentence, so "Where is my order?" was answered with "We
-- have received your dispatch". It now says "delivery question", "payment details" and so on. The rest of the text,
-- and when it is sent, are unchanged.

begin;

create or replace function public.whatsapp_contact_name_from_message_v1()
returns trigger
language plpgsql
security definer
set search_path to 'pg_catalog', 'public'
as $function$
begin
  update public.whatsapp_contacts c
  set customer_name = left(btrim(new.sender_name), 200), updated_at = now()
  where nullif(btrim(c.customer_name), '') is null
    and nullif(btrim(new.sender_name), '') is not null
    and c.phone_number in (new.sender_phone, public.whatsapp_normalize_identity_phone(new.sender_phone));
  return null;
end;
$function$;

revoke all on function public.whatsapp_contact_name_from_message_v1() from public, anon, authenticated;

drop trigger if exists whatsapp_contact_name_from_message_v1 on public.whatsapp_inbound_messages;
create trigger whatsapp_contact_name_from_message_v1
after insert on public.whatsapp_inbound_messages
for each row when (new.sender_name is not null)
execute function public.whatsapp_contact_name_from_message_v1();

update public.whatsapp_contacts c
set customer_name = m.name, updated_at = now()
from (
  select distinct on (public.whatsapp_normalize_identity_phone(sender_phone))
    public.whatsapp_normalize_identity_phone(sender_phone) as phone, left(btrim(sender_name), 200) as name
  from public.whatsapp_inbound_messages
  where nullif(btrim(sender_name), '') is not null
  order by public.whatsapp_normalize_identity_phone(sender_phone), received_at desc
) m
where nullif(btrim(c.customer_name), '') is null
  and public.whatsapp_normalize_identity_phone(c.phone_number) = m.phone;

create or replace function public.whatsapp_core_c_safe_non_order_receipt(p_case_type text, p_primary_department text, p_case_id uuid)
returns text
language sql
immutable
set search_path to 'pg_catalog', 'public'
as $function$
  select format(
    'Hey there, thanks for reaching out to Oasis Baklawa! 🍯 We have received your %s and our %s team is already on it. Your case reference is %s. While you wait, tell us a little more (what you need, which products, when) and we can help even faster. A real person will reply right here!',
    case upper(btrim(coalesce(p_case_type, '')))
      when 'ENQUIRY' then 'enquiry'
      when 'COMPLAINT' then 'complaint'
      when 'PAYMENT_ADVICE' then 'payment details'
      when 'ACCOUNT_QUERY' then 'account question'
      when 'DISPATCH' then 'delivery question'
      when 'SPECIFICATION' then 'product question'
      else 'message'
    end,
    lower(replace(coalesce(nullif(upper(btrim(p_primary_department)), ''), 'CUSTOMER_SERVICE'), '_', ' ')),
    left(p_case_id::text, 8)
  );
$function$;

commit;
