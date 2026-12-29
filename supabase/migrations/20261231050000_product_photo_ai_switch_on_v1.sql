-- Owner-approved switch-on of AI product photo clean-up (29 Dec 2026).
-- The limits set by 20261231000000 are not changed: USD 5 a day, USD 25 a month, 20 photos a person a day.
-- Switching off again takes a further reviewed migration setting enabled = false.
update public.product_photo_ai_policy_v1
   set enabled = true, disabled_reason = null;
