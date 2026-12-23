import { bufferSenderKey, contactPhoneForSenderKey } from "./whatsappBufferReconcilerPure.ts";
import { flushGovernedWhatsappBuffer } from "./whatsappBufferReconciler.ts";
import { runCommercialSync } from "./whatsappCommercialSync.ts";

function equal(actual: unknown, expected: unknown) {
  if (JSON.stringify(actual) !== JSON.stringify(expected)) {
    throw new Error(`Expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`);
  }
}

type Row = Record<string, unknown>;

/** A small in-memory stand-in for the PostgREST calls these modules make. */
function fakeAdmin(tables: Record<string, Row[]>) {
  return {
    from(name: string) {
      const filters: Array<(row: Row) => boolean> = [];
      let patch: Row | null = null;
      const query = {
        select: () => query,
        order: () => query,
        limit: () => query,
        gte: () => query,
        not: () => query,
        update: (values: Row) => (patch = values, query),
        eq: (column: string, value: unknown) => (filters.push((r) => r[column] === value), query),
        in: (column: string, values: unknown[]) => (filters.push((r) => values.includes(r[column])), query),
        maybeSingle: () => {
          const found = (tables[name] ?? []).find((r) => filters.every((f) => f(r)));
          return Promise.resolve({ data: found ?? null, error: null });
        },
        then: (resolve: (value: { data: Row[]; error: null }) => unknown) => {
          const rows = (tables[name] ?? []).filter((r) => filters.every((f) => f(r)));
          if (patch) rows.forEach((r) => Object.assign(r, patch));
          return Promise.resolve({ data: rows.map((r) => ({ ...r })), error: null }).then(resolve);
        },
      };
      return query;
    },
  } as never;
}

Deno.test("senders from different countries never share a buffer key", () => {
  equal(bufferSenderKey("919876543210"), "9876543210");
  equal(bufferSenderKey("9876543210"), "9876543210");
  equal(bufferSenderKey("449876543210"), "+449876543210");
  equal(bufferSenderKey("+449876543210"), "+449876543210");
  equal(contactPhoneForSenderKey("9876543210"), "919876543210");
  equal(contactPhoneForSenderKey("+449876543210"), "449876543210");
});

Deno.test("a row left in flushing is flushed once and never claimed again", async () => {
  const buffer = [{ id: "b1", sender_phone: "9876543210", created_at: "2026-01-01T00:00:00Z", bundle_status: "flushing" }];
  const admin = fakeAdmin({
    whatsapp_buffer: buffer,
    whatsapp_contacts: [{ id: "c1", phone_number: "919876543210" }],
    whatsapp_messages: [{ packet_id: "p1", contact_id: "c1", direction: "inbound" }],
  });
  const first = await flushGovernedWhatsappBuffer(admin, { idleSeconds: 0 });
  equal([first.rowsFlushed, first.staleFlushingRecovered, buffer[0].bundle_status], [1, 1, "flushed"]);
  equal((await flushGovernedWhatsappBuffer(admin, { idleSeconds: 0 })).rowsFlushed, 0);
});

Deno.test("a failed commercial sync is retried by a later run", async () => {
  const row = { packet_id: "p1", version: 1, synced_version: 0, attempts: 0, pending: true };
  const admin = fakeAdmin({ whatsapp_packet_commercial_sync: [row] });
  const failed = await runCommercialSync(admin, ["p1"], () => Promise.reject(new Error("down")));
  equal([failed.failures.length, row.attempts, row.synced_version], [1, 1, 0]);
  const retried = await runCommercialSync(admin, [], () => Promise.resolve({ linked: 2 }));
  equal([retried.linked, row.synced_version], [2, 1]);
});
