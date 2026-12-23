import { serve } from "https://deno.land/std@0.168.0/http/server.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};

serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: corsHeaders });
  if (req.method !== "POST") {
    return new Response(JSON.stringify({ ok: false, error: "Method not allowed" }), {
      status: 405,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? "";
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  if (!supabaseUrl || !serviceKey) {
    return new Response(JSON.stringify({ ok: false, error: "Service configuration unavailable" }), {
      status: 503,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }
  if ((req.headers.get("Authorization") ?? "") !== `Bearer ${serviceKey}`) {
    return new Response(JSON.stringify({ ok: false, error: "Trusted parser caller required" }), {
      status: 401,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }

  const cronBody = await req.json().catch(() => ({})) as { buffer_id?: string; bufferId?: string };
  const replayBufferId = String(cronBody.buffer_id ?? cronBody.bufferId ?? "").trim();

  try {
    const stitcherResponse = await fetch(`${supabaseUrl.replace(/\/$/, "")}/functions/v1/whatsapp-message-stitcher`, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Authorization: `Bearer ${serviceKey}`,
      },
      body: JSON.stringify({
        trigger: "cron-stitcher-recovery",
        ...(replayBufferId ? { buffer_id: replayBufferId } : {}),
      }),
      signal: AbortSignal.timeout(120_000),
    });
    const stitcherBody = await stitcherResponse.json().catch(() => ({}));
    return new Response(JSON.stringify({
      ok: stitcherResponse.ok,
      retired_banyan_ai: true,
      canonical_path: "/admin/operator-inbox",
      stitcher: stitcherBody,
    }), {
      status: stitcherResponse.ok ? 200 : 207,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  } catch (error) {
    const detail = error instanceof Error ? error.message : "STITCHER_RECOVERY_FAILED";
    console.error("[banyan-central-parser] stitcher recovery failed", detail);
    return new Response(JSON.stringify({
      ok: false,
      retired_banyan_ai: true,
      canonical_path: "/admin/operator-inbox",
      error: detail,
    }), {
      status: 500,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }
});
