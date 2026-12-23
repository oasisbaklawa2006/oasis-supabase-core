// Retries commercial-evidence sync until it succeeds. Core's trigger records each packet
// change in whatsapp_packet_commercial_sync within the stitching transaction.
import type { SupabaseClient } from "npm:@supabase/supabase-js@2.45.0";

const RETRY_BATCH = 50;
const TABLE = "whatsapp_packet_commercial_sync";

type SyncRow = { packet_id: string; version: number; attempts: number };
export type CommercialSyncResult = {
  linked: number;
  failures: Array<{ packetId: string; error: string }>;
};

/** Reads pending rows, plus the rows for this run's packets, before any sync starts. */
async function readSyncRows(
  admin: SupabaseClient,
  packetIds: string[],
): Promise<Map<string, SyncRow>> {
  const columns = "packet_id, version, attempts";
  const pending = await admin.from(TABLE).select(columns).eq("pending", true)
    .order("updated_at").limit(RETRY_BATCH);
  const current = packetIds.length > 0
    ? await admin.from(TABLE).select(columns).in("packet_id", packetIds)
    : { data: [], error: null };
  const error = pending.error ?? current.error;
  // Without the table (migration not applied yet) this run's packets still sync once.
  if (error) console.warn("[whatsapp-commercial-sync] retry ledger unavailable", error.message);
  return new Map(
    [...(pending.data ?? []), ...(current.data ?? [])].map((row) => [
      String(row.packet_id),
      row as SyncRow,
    ]),
  );
}

async function record(
  admin: SupabaseClient,
  row: SyncRow,
  values: Record<string, unknown>,
): Promise<void> {
  // A newer version must stay pending, so the write applies only to the version read.
  // A failed write leaves the row pending, so it must not stop the other packets.
  try {
    const { error } = await admin.from(TABLE)
      .update({ ...values, updated_at: new Date().toISOString() })
      .eq("packet_id", row.packet_id)
      .eq("version", row.version);
    if (error) throw new Error(error.message);
  } catch (error) {
    console.warn(
      "[whatsapp-commercial-sync] ledger write failed",
      error instanceof Error ? error.message : "unknown",
    );
  }
}

export async function runCommercialSync(
  admin: SupabaseClient,
  packetIds: string[],
  sync: (packetId: string) => Promise<{ linked: number }>,
): Promise<CommercialSyncResult> {
  const rows = await readSyncRows(admin, packetIds);
  const result: CommercialSyncResult = { linked: 0, failures: [] };
  for (const packetId of new Set([...packetIds, ...rows.keys()])) {
    const row = rows.get(packetId);
    try {
      result.linked += (await sync(packetId)).linked;
      if (row) await record(admin, row, { synced_version: row.version, last_error: null });
    } catch (error) {
      const message = error instanceof Error ? error.message : "COMMERCIAL_SYNC_FAILED";
      result.failures.push({ packetId, error: message });
      if (row) {
        await record(admin, row, { attempts: row.attempts + 1, last_error: message.slice(0, 500) });
      }
    }
  }
  return result;
}
