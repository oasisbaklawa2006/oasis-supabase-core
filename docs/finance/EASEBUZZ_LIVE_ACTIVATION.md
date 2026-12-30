# Easebuzz live checkout: switching it on

The code is in place and switched off. Each step below needs the owner's approval.

1. Release migration `20261231130000` through the protected database release.
2. Deploy `payment-provider-create-session` to production with `verify_jwt=false`.
3. Add Edge secrets in Supabase (never in a repository or a chat): `EASEBUZZ_MERCHANT_KEY`, `EASEBUZZ_SALT`, and
   `EASEBUZZ_RECEIPT_EMAIL` (used only when a buyer has no email).
4. In the Easebuzz dashboard, set the transaction webhook to
   `https://tcxvcatsqqertcnycuop.supabase.co/functions/v1/payment-provider-create-session/callback`.
5. Set `EASEBUZZ_ENABLED=true`, and in the Buyer app's production build set `EXPO_PUBLIC_ONLINE_PAYMENT_ENABLED=true`
   and `EXPO_PUBLIC_PAYMENT_CHECKOUT_HOST_SUFFIXES=pay.easebuzz.in`.
6. Make one small real payment. It must show as an uploaded gateway payment for Finance to verify, exactly once.

A confirmed payment that Core cannot settle is kept in `payment_gateway_provider_events` (the intent stays `pending`);
Finance reconciles it against the Easebuzz dashboard. Turning `EASEBUZZ_ENABLED` off stops new checkouts and still
records results of payments already started.
