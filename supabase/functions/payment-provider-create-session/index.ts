import { handleEasebuzzPayment, LIVE_PROJECT_URL } from "../_shared/easebuzzPayment.ts";
import { handleQaPayment } from "../_shared/qaBuyerPayment.ts";

// The project decides the path: production takes real payments, everything else keeps the sandbox-only QA handler
// (which itself refuses any project but QA).
const env = (name: string) => Deno.env.get(name);

Deno.serve((request) =>
  env("SUPABASE_URL") === LIVE_PROJECT_URL
    ? handleEasebuzzPayment(request, env, fetch)
    : handleQaPayment(request, env, fetch)
);
