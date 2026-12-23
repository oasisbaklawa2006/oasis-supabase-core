// WhatsApp packet orchestrator.
// Packet mutation authority belongs to Core RPC stitch_whatsapp_messages_atomic;
// this Edge Function discovers/groups inbound rows, backfills packet-complete
// commercial evidence, then invokes the Core-owned AI worker automatically.
import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2.45.0";
import { flushGovernedWhatsappBuffer } from "../_shared/whatsappBufferReconciler.ts";
import { runCommercialSync } from "../_shared/whatsappCommercialSync.ts";
import { groupMessagesByStitchingWindow, partitionUnstitchedByContactAuthority } from "../_shared/whatsappStitchingWindow.ts";
import { projectFunctionUrl } from "../_shared/projectEnv.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-supabase-client-platform, x-supabase-client-platform-version, x-supabase-client-runtime, x-supabase-client-runtime-version",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

type UnstitchedMessage = {
  id: string;
  contact_id: string;
  direction: string;
  content: string | null;
  created_at: string;
  message_timestamp: string | null;
  provider_message_id: string | null;
};

type SourceMessage = {
  id: string;
  provider_message_id: string;
  message_type: string | null;
};

type StitcherRequest = {
  windowSeconds?: number;
  batchSize?: number;
  providerMessageId?: string;
  provider_message_id?: string;
  bufferId?: string;
  buffer_id?: string;
};

const DEFAULT_WINDOW_SECONDS = 300;
const DEFAULT_BATCH_SIZE = 100;
const AI_WORKER_CONCURRENCY = 3;

async function syncCommercialEvidenceForPacket(
  admin: SupabaseClient,
  packetId: string,
): Promise<{ linked: number; potentialOrderId: string | null }> {
  const { data: packetMessages, error: packetMessagesError } = await admin
    .from("whatsapp_messages")
    .select("provider_message_id")
    .eq("packet_id", packetId)
    .eq("direction", "inbound")
    .order("packet_sequence", { ascending: true });
  if (packetMessagesError) throw new Error(`Packet evidence lookup failed: ${packetMessagesError.message}`);

  const providerIds = [...new Set((packetMessages ?? [])
    .map((row) => String(row.provider_message_id ?? "").trim())
    .filter(Boolean))];
  if (providerIds.length === 0) return { linked: 0, potentialOrderId: null };

  const { data: anchors, error: anchorError } = await admin
    .from("whatsapp_commercial_evidence")
    .select("potential_order_id")
    .in("provider_message_id", providerIds)
    .order("captured_at", { ascending: true })
    .limit(1);
  if (anchorError) throw new Error(`Commercial anchor lookup failed: ${anchorError.message}`);
  const anchorPotentialId = String(anchors?.[0]?.potential_order_id ?? "").trim();
  if (!anchorPotentialId) return { linked: 0, potentialOrderId: null };

  const { data: sources, error: sourceError } = await admin
    .from("whatsapp_inbound_messages")
    .select("id, provider_message_id, message_type")
    .in("provider_message_id", providerIds)
    .order("received_at", { ascending: true });
  if (sourceError) throw new Error(`Core source lookup failed: ${sourceError.message}`);

  let linked = 0;
  let potentialOrderId = anchorPotentialId;
  for (const source of (sources ?? []) as SourceMessage[]) {
    const { data: potential, error: potentialError } = await admin.rpc("capture_whatsapp_potential_order", {
      p_source_message_id: source.id,
      p_order_like: true,
      p_interpretation_failed: false,
      p_evidence: {
        packet_context_backfill: true,
        message_packet_id: packetId,
        authority: "stitcher_packet_complete",
      },
    });
    if (potentialError || !potential?.id) {
      throw new Error(`Packet potential lineage failed: ${potentialError?.message ?? "missing potential order"}`);
    }
    potentialOrderId = String(potential.id);

    const messageType = String(source.message_type ?? "text").toLowerCase();
    const { error: evidenceError } = await admin.rpc("capture_whatsapp_commercial_fragment_for_potential", {
      p_potential_order_id: potentialOrderId,
      p_source_message_id: source.id,
      p_media_count: messageType === "text" ? 0 : 1,
      p_interpretation_failed: false,
      p_evidence: {
        packet_context_backfill: true,
        message_packet_id: packetId,
        authority: "stitcher_packet_complete",
      },
    });
    if (evidenceError) throw new Error(`Packet commercial evidence failed: ${evidenceError.message}`);
    linked += 1;
  }

  return { linked, potentialOrderId };
}

async function resolveRecoveryPacketId(
  admin: SupabaseClient,
  providerMessageId: string,
): Promise<string | null> {
  const normalized = providerMessageId.trim();
  if (!normalized) return null;
  const { data, error } = await admin
    .from("whatsapp_messages")
    .select("packet_id")
    .eq("provider_message_id", normalized)
    .not("packet_id", "is", null)
    .order("created_at", { ascending: false })
    .order("id", { ascending: false })
    .limit(1);
  if (error) throw new Error(`Recovery packet lookup failed: ${error.message}`);
  const packetId = String(data?.[0]?.packet_id ?? "").trim();
  return packetId || null;
}

async function invokePacketAiWorker(
  serviceKey: string,
  packetId: string,
): Promise<{ packetId: string; ok: boolean; status: number; error?: string }> {
  try {
    // Built from the runtime's own project URL, never from request data.
    const endpoint = projectFunctionUrl(Deno.env.get("SUPABASE_URL") ?? "", "whatsapp-packet-ai-worker");
    const response = await fetch(endpoint, {
      method: "POST",
      // A redirect would carry the service-role key to another host.
      redirect: "error",
      headers: {
        "Content-Type": "application/json",
        "Authorization": `Bearer ${serviceKey}`,
      },
      body: JSON.stringify({ packet_id: packetId }),
      signal: AbortSignal.timeout(70_000),
    });
    const body = await response.json().catch(() => ({})) as Record<string, unknown>;
    return {
      packetId,
      ok: response.ok && body.success === true,
      status: response.status,
      ...(response.ok && body.success === true ? {} : { error: String(body.error ?? `HTTP_${response.status}`) }),
    };
  } catch (error) {
    return { packetId, ok: false, status: 0, error: error instanceof Error ? error.message : "AI_WORKER_FAILED" };
  }
}

async function runAiWorkersBounded(
  serviceKey: string,
  packetIds: string[],
): Promise<Array<{ packetId: string; ok: boolean; status: number; error?: string }>> {
  const results: Array<[number, { packetId: string; ok: boolean; status: number; error?: string }]> = [];
  // One iterator shared by all workers, so each packet is taken exactly once.
  const queue = packetIds.entries();
  const workers = Array.from({ length: Math.min(AI_WORKER_CONCURRENCY, packetIds.length) }, async () => {
    for (const [index, packetId] of queue) {
      results.push([index, await invokePacketAiWorker(serviceKey, packetId)]);
    }
  });
  await Promise.all(workers);
  return results.sort(([a], [b]) => a - b).map(([, result]) => result);
}

serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: corsHeaders });
  if (req.method !== "POST") {
    return new Response(JSON.stringify({ error: "Method not allowed" }), { status: 405, headers: { ...corsHeaders, "Content-Type": "application/json" } });
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? "";
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  if (!supabaseUrl || !serviceKey) {
    return new Response(JSON.stringify({ success: false, error: "Service configuration unavailable" }), { status: 503, headers: { ...corsHeaders, "Content-Type": "application/json" } });
  }
  if ((req.headers.get("Authorization") ?? "") !== `Bearer ${serviceKey}`) {
    return new Response(JSON.stringify({ success: false, error: "Trusted stitcher caller required" }), { status: 401, headers: { ...corsHeaders, "Content-Type": "application/json" } });
  }

  try {
    const body = await req.json().catch(() => ({})) as StitcherRequest;
    const windowSeconds = Math.min(3600, Math.max(30, Number(body.windowSeconds) || DEFAULT_WINDOW_SECONDS));
    const batchSize = Math.min(500, Math.max(1, Number(body.batchSize) || DEFAULT_BATCH_SIZE));
    const recoveryProviderMessageId = String(body.providerMessageId ?? body.provider_message_id ?? "").trim();
    const replayBufferId = String(body.bufferId ?? body.buffer_id ?? "").trim();
    const admin = createClient(supabaseUrl, serviceKey);

    const { data, error } = await admin
      .from("whatsapp_messages")
      .select("id, contact_id, direction, content, created_at, message_timestamp, provider_message_id")
      .eq("is_raw", true)
      .is("packet_id", null)
      .eq("direction", "inbound")
      // Rows without a contact can never be stitched; they must not fill every batch.
      .not("contact_id", "is", null)
      .order("created_at", { ascending: true })
      .limit(batchSize);
    if (error) throw new Error(`Failed to find unstitched messages: ${error.message}`);

    const { count: orphaned } = await admin
      .from("whatsapp_messages")
      .select("id", { count: "exact", head: true })
      .eq("is_raw", true)
      .is("packet_id", null)
      .eq("direction", "inbound")
      .is("contact_id", null);
    if (orphaned) console.warn("[whatsapp-message-stitcher] inbound rows without a contact", orphaned);

    const unstitched = (data ?? []) as UnstitchedMessage[];
    const { stitchable, rejectedIds } = partitionUnstitchedByContactAuthority(unstitched);
    if (rejectedIds.length > 0) {
      console.warn(
        "[whatsapp-message-stitcher] quarantined unstitched rows missing contact authority",
        JSON.stringify({ rejectedIds }),
      );
    }

    const groupsByContact = groupMessagesByStitchingWindow(stitchable, windowSeconds);
    let groupsProcessed = 0;
    let fragmentsLinked = 0;
    let commercialFragmentsLinked = 0;
    const packetIds = new Set<string>();

    const recoveryPacketId = await resolveRecoveryPacketId(admin, recoveryProviderMessageId);
    if (recoveryPacketId) packetIds.add(recoveryPacketId);

    const sync = (packetId: string) => syncCommercialEvidenceForPacket(admin, packetId);

    for (const contact of groupsByContact) {
      for (const group of contact.groups) {
        if (group.messages.length === 0) continue;
        const { data: packetId, error: rpcError } = await admin.rpc("stitch_whatsapp_messages_atomic", {
          p_contact_id: contact.contact_id,
          p_message_ids: group.messages.map((m) => m.id),
          p_window_seconds: windowSeconds,
        });
        if (rpcError || !packetId) {
          // A group that keeps failing must not stop retries for committed packets.
          await runCommercialSync(admin, [...packetIds], sync);
          throw new Error(`Core packet authority failed for contact ${contact.contact_id}: ${rpcError?.message ?? "missing packet id"}`);
        }
        packetIds.add(String(packetId));
        groupsProcessed += 1;
        fragmentsLinked += group.messages.length;
      }
    }

    const commercialSync = await runCommercialSync(admin, [...packetIds], sync);
    const commercialFailures = commercialSync.failures;
    commercialFragmentsLinked += commercialSync.linked;
    if (commercialFailures.length > 0) {
      console.warn("[whatsapp-message-stitcher] commercial sync failures", JSON.stringify(commercialFailures));
    }

    const packetIdList = [...packetIds];
    const aiResults = await runAiWorkersBounded(serviceKey, packetIdList);
    const aiFailures = aiResults.filter((result) => !result.ok);
    if (aiFailures.length > 0) {
      console.warn("[whatsapp-message-stitcher] packet AI failures", JSON.stringify(aiFailures));
    }

    let bufferFlush = {
      rowsFlushed: 0,
      sendersProcessed: 0,
      sendersWaiting: 0,
      staleFlushingRecovered: 0,
      flushedBufferIds: [] as string[],
      linkedPacketIds: [] as string[],
    };
    try {
      bufferFlush = await flushGovernedWhatsappBuffer(admin, {
        bufferIds: replayBufferId ? [replayBufferId] : undefined,
        idleSeconds: replayBufferId ? 0 : undefined,
      });
    } catch (bufferError) {
      console.warn(
        "[whatsapp-message-stitcher] buffer flush failed",
        bufferError instanceof Error ? bufferError.message : String(bufferError),
      );
    }

    const hasFailures = commercialFailures.length > 0 || aiFailures.length > 0;
    return new Response(JSON.stringify({
      success: !hasFailures,
      ok: !hasFailures,
      messagesProcessed: stitchable.length,
      messagesQuarantined: rejectedIds.length,
      quarantinedMessageIds: rejectedIds,
      groupsProcessed,
      fragmentsLinked,
      commercialFragmentsLinked,
      commercialFailures,
      packetIds: packetIdList,
      recoveryProviderMessageId: recoveryProviderMessageId || null,
      replayBufferId: replayBufferId || null,
      bufferFlush,
      aiResults,
      config: { windowSeconds, batchSize, aiWorkerConcurrency: AI_WORKER_CONCURRENCY },
    }), { status: hasFailures ? 207 : 200, headers: { ...corsHeaders, "Content-Type": "application/json" } });
  } catch (e) {
    const message = e instanceof Error ? e.message : "Unknown error";
    console.error("[whatsapp-message-stitcher]", message);
    return new Response(JSON.stringify({ success: false, ok: false, error: message }), { status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" } });
  }
});
