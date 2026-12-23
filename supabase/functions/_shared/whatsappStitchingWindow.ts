export interface StitchableMessage {
  id: string;
  contact_id: string;
  content: string | null;
  created_at: string;
  provider_message_id?: string | null;
}

export interface StitchingWindowGroup<T extends StitchableMessage = StitchableMessage> {
  messages: T[];
  first_message_at: string;
  last_message_at: string;
}

export interface ContactStitchingGroups<T extends StitchableMessage = StitchableMessage> {
  contact_id: string;
  groups: StitchingWindowGroup<T>[];
}

export function groupMessagesByStitchingWindow<T extends StitchableMessage>(
  unstitchedMessages: T[],
  windowSeconds: number,
): ContactStitchingGroups<T>[] {
  const groupedByContact = new Map<string, T[]>();
  for (const msg of unstitchedMessages) {
    // Rows come from the database, where contact_id can be null despite the type.
    const rawContactId: unknown = msg.contact_id;
    const contactId = rawContactId === null || rawContactId === undefined ? "" : String(rawContactId);
    if (!contactId) continue;
    const bucket = groupedByContact.get(contactId);
    if (bucket) bucket.push(msg);
    else groupedByContact.set(contactId, [msg]);
  }
  const packetsByContact: ContactStitchingGroups<T>[] = [];
  for (const [contactId, messages] of groupedByContact) {
    const groups: StitchingWindowGroup<T>[] = [];
    let currentGroup: StitchingWindowGroup<T> = {
      messages: [],
      first_message_at: String(messages[0].created_at),
      last_message_at: String(messages[0].created_at),
    };
    for (const msg of messages) {
      const msgTime = new Date(String(msg.created_at)).getTime();
      const lastTime = new Date(currentGroup.last_message_at).getTime();
      const timeDiffSeconds = (msgTime - lastTime) / 1000;
      if (timeDiffSeconds <= windowSeconds && currentGroup.messages.length > 0) {
        currentGroup.messages.push(msg);
        currentGroup.last_message_at = String(msg.created_at);
      } else if (currentGroup.messages.length === 0) {
        currentGroup.messages.push(msg);
        currentGroup.first_message_at = String(msg.created_at);
        currentGroup.last_message_at = String(msg.created_at);
      } else {
        groups.push(currentGroup);
        currentGroup = {
          messages: [msg],
          first_message_at: String(msg.created_at),
          last_message_at: String(msg.created_at),
        };
      }
    }
    if (currentGroup.messages.length > 0) groups.push(currentGroup);
    packetsByContact.push({ contact_id: contactId, groups });
  }
  return packetsByContact;
}

export function isWithinAppendWindow(
  existingLastMessageAt: string,
  newEarliestMessageAt: string,
  windowSeconds: number,
): boolean {
  const gapSeconds = (new Date(newEarliestMessageAt).getTime() - new Date(existingLastMessageAt).getTime()) / 1000;
  return gapSeconds >= 0 && gapSeconds <= windowSeconds;
}

export interface DuplicatePartitionResult<T extends StitchableMessage> {
  primary: T[];
  duplicates: T[];
}

export function partitionDuplicateProviderMessages<T extends StitchableMessage>(
  messages: T[],
): DuplicatePartitionResult<T> {
  const seen = new Set<string>();
  const primary: T[] = [];
  const duplicates: T[] = [];
  for (const message of messages) {
    const providerMessageId = message.provider_message_id?.trim();
    if (!providerMessageId) {
      primary.push(message);
      continue;
    }
    if (seen.has(providerMessageId)) {
      duplicates.push(message);
      continue;
    }
    seen.add(providerMessageId);
    primary.push(message);
  }
  return { primary, duplicates };
}

export function stitchedTextFor(messages: Pick<StitchableMessage, "content">[]): string {
  return messages.map((m) => String(m.content ?? "").trim()).filter(Boolean).join("\n");
}

export function mergeStitchedText(priorText: string | undefined | null, additionalMessages: Pick<StitchableMessage, "content">[]): string {
  const additionalText = stitchedTextFor(additionalMessages);
  return [priorText ?? "", additionalText].filter(Boolean).join("\n");
}

export function partitionUnstitchedByContactAuthority<T extends { id: string; contact_id: string | null | undefined }>(
  messages: T[],
): { stitchable: T[]; rejectedIds: string[] } {
  const stitchable: T[] = [];
  const rejectedIds: string[] = [];
  for (const message of messages) {
    if (typeof message.contact_id === "string" && message.contact_id.trim().length > 0) stitchable.push(message);
    else rejectedIds.push(message.id);
  }
  return { stitchable, rejectedIds };
}
