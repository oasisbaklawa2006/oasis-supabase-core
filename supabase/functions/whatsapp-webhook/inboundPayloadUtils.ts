/** True when any Meta entry/change carries a non-empty inbound messages array. */
export function payloadContainsInboundMessages(payload: unknown): boolean {
  if (!payload || typeof payload !== "object") return false;
  const root = payload as Record<string, unknown>;
  if (!Array.isArray(root.entry)) return false;
  return root.entry.some((rawEntry) => {
    const entry = rawEntry as Record<string, unknown>;
    if (!Array.isArray(entry.changes)) return false;
    return entry.changes.some((rawChange) => {
      const change = rawChange as Record<string, unknown>;
      const value = change.value as Record<string, unknown> | undefined;
      const messages = value?.messages;
      return Array.isArray(messages) && messages.length > 0;
    });
  });
}

function copyTopLevelFields(
  root: Record<string, unknown>,
): Record<string, unknown> {
  const copy: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(root)) {
    if (key !== "entry") copy[key] = value;
  }
  return copy;
}

/**
 * Expand a Meta webhook payload into one synthetic payload per inbound message.
 * Each synthetic payload contains exactly one entry, one change, and one message so
 * `extractPayloadFields` (entry[0]/changes[0]/messages[0]) cannot alias another slice.
 */
export function enumerateInboundPayloads(payload: unknown): unknown[] {
  if (!payload || typeof payload !== "object") return [payload];
  const root = payload as Record<string, unknown>;
  if (!Array.isArray(root.entry)) return [payload];

  const singles: unknown[] = [];
  for (let entryIndex = 0; entryIndex < root.entry.length; entryIndex++) {
    const entry = root.entry[entryIndex] as Record<string, unknown>;
    const changes = entry.changes;
    if (!Array.isArray(changes)) continue;
    for (let changeIndex = 0; changeIndex < changes.length; changeIndex++) {
      const change = changes[changeIndex] as Record<string, unknown>;
      const value = change.value as Record<string, unknown> | undefined;
      const messages = value?.messages;
      if (!Array.isArray(messages) || messages.length === 0) continue;
      for (
        let messageIndex = 0;
        messageIndex < messages.length;
        messageIndex++
      ) {
        const message = messages[messageIndex] as Record<string, unknown>;
        const isolatedValue: Record<string, unknown> = {};
        if (value) {
          for (const [key, fieldValue] of Object.entries(value)) {
            if (key === "messages" || key === "statuses") continue;
            isolatedValue[key] = fieldValue;
          }
        }
        isolatedValue.messages = [message];
        const sender = typeof message.from === "string" ? message.from : null;
        if (Array.isArray(value?.contacts)) {
          const contacts = (value.contacts as Record<string, unknown>[]).filter(
            (contact) => sender && contact.wa_id === sender,
          );
          // Never inherit the first contact's profile for a different message sender.
          isolatedValue.contacts = contacts;
        }

        singles.push({
          ...copyTopLevelFields(root),
          entry: [{
            ...structuredClone(entry),
            changes: [{
              ...structuredClone(change),
              value: isolatedValue,
            }],
          }],
        });
      }
    }
  }
  return singles.length > 0 ? singles : [payload];
}

function asObject(value: unknown): Record<string, unknown> {
  return value && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : {};
}

function firstText(...values: unknown[]): string {
  for (const value of values) {
    const text = typeof value === "string" ? value : asObject(value).body;
    if (typeof text === "string" && text.trim()) return text.trim();
  }
  return "";
}

function firstMedia(...values: unknown[]): Record<string, unknown> {
  return values.map(asObject).find((value) => Object.keys(value).length > 0) ??
    {};
}

export function extractPayloadFields(payload: unknown) {
  const root = asObject(payload);
  const data = asObject(root.data);
  const entry = asObject(Array.isArray(root.entry) ? root.entry[0] : null);
  const change = asObject(
    Array.isArray(entry.changes) ? entry.changes[0] : null,
  );
  const meta = asObject(change.value);
  const envelopes = [asObject(root.payload), asObject(data.payload)];
  const container =
    envelopes.find(({ message }) =>
      firstText(message) !== "" || Object.keys(asObject(message)).length > 0
    ) ??
      envelopes.find(({ mobile, from, sender }) =>
        firstText(mobile, from, sender) !== ""
      ) ?? data;
  const rawMessage = Array.isArray(meta.messages)
    ? meta.messages[0]
    : container.message ?? root.message;
  const message = asObject(rawMessage);
  const contact = asObject(
    (Array.isArray(meta.contacts) ? meta.contacts[0] : null) ??
      container.contact ?? root.contact,
  );
  const explicitType = firstText(
    message.type,
    root.messageType,
    container.type,
    root.type,
  ).toLowerCase();
  const typedMedia = [
    {
      type: "audio",
      value: firstMedia(message.audio, container.audio, root.audio),
    },
    {
      type: "image",
      value: firstMedia(message.image, container.image, root.image),
    },
    {
      type: "document",
      value: firstMedia(message.document, container.document, root.document),
    },
    {
      type: "video",
      value: firstMedia(message.video, container.video, root.video),
    },
  ].filter(({ value }) => Object.keys(value).length > 0);
  const selected = typedMedia.find(({ type }) => type === explicitType) ??
    typedMedia.at(0);
  const media = selected
    ? selected.value
    : firstMedia(message.media, container.media, root.media);
  const mediaUrl = firstText(
    media.url,
    media.link,
    media.media_url,
    root.mediaUrl,
    root.media_url,
    container.media_url,
  ) || null;
  const mediaMime = firstText(
    media.mime_type,
    media.mimeType,
    root.mediaMimeType,
    root.media_mime_type,
    container.media_mime_type,
  );
  const inferredType = selected
    ? selected.type
    : (mediaMime.startsWith("audio/")
      ? "audio"
      : mediaMime === "application/pdf"
      ? "document"
      : "image");
  const hasMedia = Boolean(mediaUrl || firstText(media.id));
  const attachments = message.attachments ?? container.attachments ??
    root.attachments;
  const mediaCount = Math.max(
    typedMedia.length,
    Array.isArray(attachments) ? attachments.length : 0,
    Number(hasMedia),
  );
  const messageType = explicitType || (hasMedia ? inferredType : "text");
  const timestamp = message.timestamp ?? container.timestamp ?? root.timestamp;
  return {
    senderPhone: firstText(
      message.from,
      container.mobile,
      container.from,
      container.sender,
      root.from,
      root.sender,
      root.mobile,
      contact.wa_id,
      root.waId,
    ),
    messageBody: firstText(
      message.text,
      message.body,
      message.caption,
      media.caption,
      container.text,
      container.body,
      root.text,
      root.body,
      rawMessage,
    ),
    messageType,
    mediaUrl,
    mediaMime: mediaMime ||
      (messageType === "audio" ? "audio/ogg" : "image/jpeg"),
    mediaCount,
    hasMedia,
    messageId: firstText(
      container._id,
      container.id,
      container.message_id,
      message.id,
      root.messageId,
      root.id,
      root.message_id,
    ) || null,
    profileName: firstText(
      asObject(contact.profile).name,
      container.sender_name,
      container.name,
      root.pushName,
      root.profileName,
      contact.name,
      root.sender_name,
    ) || null,
    timestampSec: typeof timestamp === "number" || typeof timestamp === "string"
      ? timestamp
      : null,
    conversationKey: firstText(
      asObject(message.context).id,
      asObject(container.context).id,
      asObject(root.context).id,
      container.reply_to_message_id,
      root.reply_to_message_id,
    ) || null,
  };
}
