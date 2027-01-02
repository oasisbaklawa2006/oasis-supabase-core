import { createClient } from "npm:@supabase/supabase-js@2.95.0";
import { handleShiprocketCargoWebhook, type StoreEvent } from "../_shared/shiprocketCargoWebhook.ts";

// verify_jwt is false: Shiprocket sends no JWT. The credential is the shared secret
// SHIPROCKET_CARGO_WEBHOOK_SECRET in the Authorization header. Fails closed.
// Deployment is a governed release step; this source is a candidate until then.

const admin = createClient(
  Deno.env.get("SUPABASE_URL") ?? "",
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "",
  { auth: { persistSession: false, autoRefreshToken: false } },
);

const store: StoreEvent = async ({ stream, payload, bodySha256 }) => {
  // A resend of the same body is accepted and stored once.
  const { error } = await admin.from("logistics_webhook_inbox").upsert(
    { provider_code: "shiprocket_cargo", stream, payload, body_sha256: bodySha256 },
    { onConflict: "provider_code,stream,body_sha256", ignoreDuplicates: true },
  );
  return { error: error ? { message: error.message } : null };
};

Deno.serve((req) =>
  handleShiprocketCargoWebhook(req, Deno.env.get("SHIPROCKET_CARGO_WEBHOOK_SECRET") ?? "", store)
);
