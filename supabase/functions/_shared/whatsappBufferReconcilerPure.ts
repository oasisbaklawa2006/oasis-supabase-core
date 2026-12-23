export const BUFFER_IDLE_SECONDS = 60;

export type BufferRow = {
  id: string;
  sender_phone: string;
  created_at: string;
  bundle_status: string;
};

/**
 * The buffer's sender identity. Indian numbers keep the established last-ten-digits form;
 * every other number keeps all digits behind "+", so two countries cannot share a key.
 */
export function bufferSenderKey(raw: string): string {
  const value = (raw || "").trim();
  const digits = value.replace(/\D/g, "");
  const indian = digits.length === 12 && digits.startsWith("91");
  if (indian) return digits.slice(-10);
  if (value.startsWith("+") || digits.length > 10) return `+${digits}`;
  return digits;
}

/** The whatsapp_contacts.phone_number that belongs to a sender key. */
export function contactPhoneForSenderKey(key: string): string {
  const sender = bufferSenderKey(key);
  if (sender.startsWith("+")) return sender.slice(1);
  return sender.length === 10 ? `91${sender}` : sender;
}

export function latestCreatedAtBySender(rows: BufferRow[]): Map<string, string> {
  const senderLatest = new Map<string, string>();
  for (const row of rows) {
    const sender = bufferSenderKey(row.sender_phone);
    if (!sender) continue;
    const rowMs = Date.parse(row.created_at);
    if (!Number.isFinite(rowMs)) continue;
    const existing = senderLatest.get(sender);
    if (!existing || rowMs > Date.parse(existing)) senderLatest.set(sender, row.created_at);
  }
  return senderLatest;
}

export function earliestCreatedAtBySender(rows: BufferRow[]): Map<string, string> {
  const senderEarliest = new Map<string, string>();
  for (const row of rows) {
    const sender = bufferSenderKey(row.sender_phone);
    if (!sender) continue;
    const rowMs = Date.parse(row.created_at);
    if (!Number.isFinite(rowMs)) continue;
    const existing = senderEarliest.get(sender);
    if (!existing || rowMs < Date.parse(existing)) senderEarliest.set(sender, row.created_at);
  }
  return senderEarliest;
}

export function pickIdleSenders(senderLatest: Map<string, string>, cutoffIso: string): string[] {
  const cutoffMs = Date.parse(cutoffIso);
  if (!Number.isFinite(cutoffMs)) return [];
  const eligible: string[] = [];
  for (const [sender, latest] of senderLatest) {
    const latestMs = Date.parse(latest);
    if (Number.isFinite(latestMs) && latestMs < cutoffMs) eligible.push(sender);
  }
  return eligible;
}
