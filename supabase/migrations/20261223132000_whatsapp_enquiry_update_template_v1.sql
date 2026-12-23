-- Lists the first WhatsApp reply template, for writing to a customer after the 24-hour
-- window has closed. It is added switched off: the exact language code still has to be
-- read from the provider, and a wrong code makes every send fail. A later migration
-- switches it on.
-- Contract coverage: supabase/tests/20261223131000_whatsapp_reply_templates_v1.sql
-- rollback-plan: none needed while inactive; a forward migration can delete the row.
begin;

insert into public.whatsapp_reply_templates(template_name, language_code, label, body_text, approval_reference, is_active)
values (
  'enquiry_update',
  'en',
  'Enquiry update',
  'Hello, this is Oasis Baklawa. We have an update on your enquiry. Please reply to this message so we can help you.',
  'Click2API utility template enquiry_update, approved 2026-12-24 IST',
  false
);

commit;
