import { createClient } from "npm:@supabase/supabase-js@2.95.0";

import {
  canGenerateStudioAiCopy,
  resolveSupabasePublicKey,
} from "../_shared/catalogueAiCopy.ts";
import {
  cleanUpPhoto,
  type PhotoDeps,
  readPhotoRequest,
} from "../_shared/productPhotoAi.ts";

const PROVIDER_TIMEOUT_MS = 90_000;

function json(body: unknown, status: number, origin: string | null) {
  const headers: Record<string, string> = {
    "Content-Type": "application/json",
    "Cache-Control": "no-store",
    "Vary": "Origin",
  };
  if (origin) headers["Access-Control-Allow-Origin"] = origin;
  return new Response(JSON.stringify(body), { status, headers });
}

/** Active staff with Studio AI access, or null. Any failed or missing check denies. */
async function authorizedStaff(
  req: Request,
  supabaseUrl: string,
): Promise<string | null> {
  const authorization = req.headers.get("Authorization");
  const publicKey = resolveSupabasePublicKey((name) => Deno.env.get(name));
  if (!authorization?.startsWith("Bearer ") || !publicKey) return null;
  const client = createClient(supabaseUrl, publicKey, {
    global: { headers: { Authorization: authorization } },
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data, error } = await client.auth.getUser(authorization.slice(7));
  if (error || !data.user?.id) return null;
  const { data: isStaff, error: staffError } = await client.rpc(
    "is_internal_staff",
    { _user_id: data.user.id },
  );
  if (staffError || isStaff !== true) return null;
  const allowed = await canGenerateStudioAiCopy(() =>
    client.rpc("has_ai_studio_permission_v1", { p_key: "ai_studio.ai.use" })
  );
  return allowed ? data.user.id : null;
}

const PROVIDER_MODEL = "gemini-nano-banana-3";
const PROVIDER_URL =
  `https://generativelanguage.googleapis.com/v1beta/models/${PROVIDER_MODEL}:generateContent`;

Deno.serve(async (req) => {
  const configured = Deno.env.get("AI_STUDIO_ALLOWED_ORIGIN")?.trim();
  const requested = req.headers.get("Origin");
  const origin = configured && requested === configured ? requested : null;
  if (!origin) return json({ error: "Origin not allowed" }, 403, null);
  if (req.method === "OPTIONS") {
    return new Response(null, {
      status: 204,
      headers: {
        "Access-Control-Allow-Origin": origin,
        "Access-Control-Allow-Headers":
          "authorization, content-type, x-client-info, apikey",
        "Access-Control-Allow-Methods": "POST, OPTIONS",
        "Access-Control-Max-Age": "600",
        "Vary": "Origin",
      },
    });
  }
  if (req.method !== "POST") {
    return json({ error: "Method not allowed" }, 405, origin);
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const apiKey = Deno.env.get("GEMINI_API_KEY");
  if (!supabaseUrl || !serviceKey || !apiKey) {
    return json({ error: "Photo clean-up is not configured" }, 503, origin);
  }
  const actor = await authorizedStaff(req, supabaseUrl);
  if (!actor) return json({ error: "Not allowed" }, 401, origin);
  const request = readPhotoRequest(await req.json().catch(() => null));
  if (!request) {
    return json(
      { error: "Send one JPG, PNG or WebP photo of up to 10 MB" },
      400,
      origin,
    );
  }

  const ledger = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const deps: PhotoDeps = {
    async reserve(photo, sourceSha256) {
      const { data, error } = await ledger.rpc("reserve_product_photo_ai_v1", {
        p_actor: actor,
        p_product: photo.productId,
        p_operations: photo.operations,
        p_source_sha256: sourceSha256,
      });
      if (error || !data) throw new Error("reserve unavailable");
      return data;
    },
    async generate(model, body) {
      // The policy row names the model; the address only ever carries this one.
      if (model !== PROVIDER_MODEL) throw new Error("unsupported model");
      const reply = await fetch(
        PROVIDER_URL,
        {
          method: "POST",
          redirect: "error",
          signal: AbortSignal.timeout(PROVIDER_TIMEOUT_MS),
          headers: {
            "Content-Type": "application/json",
            "x-goog-api-key": apiKey,
          },
          body: JSON.stringify(body),
        },
      );
      // A refusal is not always JSON; its status still has to reach the report.
      return {
        status: reply.status,
        body: await reply.json().catch(() => null),
      };
    },
    async settle(settlement) {
      const { data, error } = await ledger.rpc("settle_product_photo_ai_v1", {
        p_id: settlement.id,
        p_input_tokens: settlement.inputTokens,
        p_output_tokens: settlement.outputTokens,
        p_model: settlement.model,
        p_output_sha256: settlement.outputSha256,
        p_provider_response_id: settlement.responseId,
      });
      if (error || !data) throw new Error("settle unavailable");
      return data;
    },
    report(problem) {
      console.error(
        JSON.stringify({ event: "photo_provider_problem", ...problem }),
      );
    },
  };

  const result = await cleanUpPhoto(request, deps);
  if (!result.ok) {
    return json(
      { error: result.error, providerStatus: result.providerStatus },
      result.status,
      origin,
    );
  }
  return json(
    {
      mimeType: result.mimeType,
      imageBase64: result.imageBase64,
      model: result.model,
    },
    200,
    origin,
  );
});
