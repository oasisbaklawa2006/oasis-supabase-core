-- Switches on the enquiry update template. The provider's template record shows it as
-- approved, with language code en and no variables (checked 2026-12-24 IST).
-- Contract coverage: supabase/tests/20261223131000_whatsapp_reply_templates_v1.sql
-- rollback-plan: forward migration setting is_active = false for this template.
begin;

update public.whatsapp_reply_templates
set is_active = true
where template_name = 'enquiry_update' and language_code = 'en';

commit;
