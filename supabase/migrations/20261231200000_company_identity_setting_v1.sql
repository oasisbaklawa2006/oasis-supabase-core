-- One place for the company details printed on labels and shown across the apps.
-- Supplied by the owner on 31 Dec 2026. Every signed-in app reads this row
-- ("Authenticated can read app_settings"); only admins can change it.
-- An existing row is left alone, so an admin's later edit is never overwritten.

INSERT INTO public.app_settings (setting_key, setting_value)
VALUES (
  'company_identity',
  jsonb_build_object(
    'brand', 'Oasis Baklawa',
    'legal_name', 'TCF Chocolates & Gifts Pvt. Ltd.',
    'address_lines', jsonb_build_array('10/62, Kirti Nagar Industrial Area', 'New Delhi - 110015, INDIA'),
    'email', 'info@oasisbaklawa.com',
    'website', 'www.oasisbaklawa.com',
    'care_phone', '+91-9999792959',
    'care_hours', '10 AM - 6 PM, weekdays only',
    'fssai_licence_number', '13320007000438',
    'gstin', '07AAFCT0640R1ZZ',
    'allergen_statement', 'Made in facility that Processes Nuts, Soya, milk & Gluten',
    'customer_care_statement', 'If Dissatisfied. Tell us Why and send the pack along with Batch no. Place of Purchase and Bill detail. and send the Packet(s) at the Below Mentioned address.',
    'pack_declaration', 'Non standard pack as per the standards of weights and measurements act.',
    'container_buyback', 'Reusable Container Buy Back Price - 10/kg'
  )
)
ON CONFLICT (setting_key) DO NOTHING;
