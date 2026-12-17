// Normalised inbound content extraction for the WhatsApp webhook (pure; unit-tested).
//
// Meta nests content by message type: text.body, image/document/video.caption, and media by
// provider id (image.id, audio.id, ...). The emptiness check must see all of it, otherwise an
// audio-only message, or a captioned image delivered by id, is discarded as an "empty body".

type Dict = Record<string, unknown>;

function asDict(value: unknown): Dict | null {
  return value && typeof value === "object" && !Array.isArray(value)
    ? (value as Dict)
    : null;
}

function asNonEmptyString(value: unknown): string | null {
  return typeof value === "string" && value.trim() !== "" ? value : null;
}

const META_MEDIA_KINDS = ["image", "document", "video", "audio"] as const;

export interface NormalizedMetaContent {
  text: string;
  caption: string;
  mediaKind: (typeof META_MEDIA_KINDS)[number] | null;
  /** Direct URL/link, only for the kinds the webhook has always downloaded inline. */
  mediaUrl: string | null;
  /** Provider media id, or the audio link when no id is present. */
  mediaReference: string | null;
  mediaMime: string | null;
}

export function normalizeMetaMessageContent(
  message: unknown,
): NormalizedMetaContent {
  const msg = asDict(message) ?? {};
  const textField = msg.text;
  const text = typeof textField === "string"
    ? textField
    : asNonEmptyString(asDict(textField)?.body) ?? "";

  // Prefer the media object that matches the declared type, then any present one.
  const declared = typeof msg.type === "string" ? msg.type.toLowerCase() : "";
  const order = META_MEDIA_KINDS.filter((k) => k === declared).concat(
    META_MEDIA_KINDS.filter((k) => k !== declared),
  );
  let mediaKind: NormalizedMetaContent["mediaKind"] = null;
  let media: Dict | null = null;
  // A fixed lookup (no dynamic property access on untrusted input).
  const candidates = new Map<(typeof META_MEDIA_KINDS)[number], Dict | null>([
    ["image", asDict(msg.image)],
    ["document", asDict(msg.document)],
    ["video", asDict(msg.video)],
    ["audio", asDict(msg.audio)],
  ]);
  for (const kind of order) {
    const candidate = candidates.get(kind) ?? null;
    if (candidate) {
      mediaKind = kind;
      media = candidate;
      break;
    }
  }

  const caption = asNonEmptyString(media?.caption) ??
    asNonEmptyString(msg.caption) ?? "";
  const inlineKinds = new Set(["image", "document", "video"]);
  const mediaUrl = media && mediaKind && inlineKinds.has(mediaKind)
    ? asNonEmptyString(media.url) ?? asNonEmptyString(media.link)
    : null;
  const mediaReference = media
    ? asNonEmptyString(media.id) ?? asNonEmptyString(media.url) ??
      asNonEmptyString(media.link)
    : null;
  const mediaMime = media ? asNonEmptyString(media.mime_type) : null;

  return { text, caption, mediaKind, mediaUrl, mediaReference, mediaMime };
}

/** An inbound message is empty only when it carries no text, no inline media URL and no media reference. */
export function isEmptyInbound(fields: {
  messageBody?: string | null;
  mediaUrl?: string | null;
  mediaReference?: string | null;
}): boolean {
  return !fields.messageBody && !fields.mediaUrl && !fields.mediaReference;
}

// The webhook payload is untrusted and provider-shaped; fields are read defensively below.
// deno-lint-ignore no-explicit-any
// eslint-disable-next-line @typescript-eslint/no-explicit-any
export function extractPayloadFields(payload: any) {
  const entry = payload?.entry?.[0]?.changes?.[0]?.value;
  if (entry) {
    const msg = entry?.messages?.[0];
    const contact = entry?.contacts?.[0];
    const content = normalizeMetaMessageContent(msg);
    return {
      senderPhone: msg?.from || contact?.wa_id || "",
      messageBody: content.text || content.caption,
      messageType: msg?.type || "text",
      mediaUrl: content.mediaUrl,
      mediaMime: content.mediaMime || "image/jpeg",
      // Provider media id (Meta delivers nested media by id, not by URL). Counts as content so an
      // audio-only or id-only image/document message is not discarded as an empty body.
      mediaReference: content.mediaReference,
      mediaCount:
        [msg?.image, msg?.document, msg?.video, msg?.audio].filter(Boolean)
          .length,
      messageId: msg?.id || null,
      profileName: contact?.profile?.name || null,
      timestampSec: msg?.timestamp ?? null,
      conversationKey: msg?.context?.id || null,
    };
  }

  const m91 = payload?.payload?.message
    ? payload.payload
    : payload?.data?.payload?.message
    ? payload.data.payload
    : payload?.payload &&
        (payload.payload?.mobile || payload.payload?.from ||
          payload.payload?.sender)
    ? payload.payload
    : null;
  if (m91) {
    const message = m91.message || {};
    const media = message.media || message.image || message.document ||
      message.video || null;
    const text = message.text?.body || message.text || message.caption ||
      media?.caption || m91.text || "";
    return {
      senderPhone: m91.mobile || m91.from || m91.sender || m91.contact?.wa_id ||
        "",
      messageBody: typeof text === "string" ? text : (text?.body || ""),
      messageType: message.type || m91.type || (media ? "image" : "text"),
      mediaUrl: media?.url || media?.link || media?.media_url || null,
      mediaMime: media?.mime_type || media?.mimeType || "image/jpeg",
      mediaReference: null as string | null,
      mediaCount: Array.isArray(message?.attachments)
        ? message.attachments.length
        : (media ? 1 : 0),
      messageId: m91._id || m91.id || m91.message_id || message.id || null,
      profileName: m91.sender_name || m91.name || m91.contact?.profile?.name ||
        null,
      timestampSec: m91.timestamp ?? message.timestamp ?? null,
      conversationKey: message?.context?.id || m91?.context?.id ||
        m91?.reply_to_message_id || null,
    };
  }

  const fallbackMessage = typeof payload?.body === "string"
    ? payload.body
    : typeof payload?.data?.body === "string"
    ? payload.data.body
    : typeof payload?.text?.body === "string"
    ? payload.text.body
    : typeof payload?.text === "string"
    ? payload.text
    : typeof payload?.message === "string"
    ? payload.message
    : "";
  return {
    senderPhone: payload?.from || payload?.sender || payload?.mobile ||
      payload?.data?.from || payload?.contact?.wa_id || payload?.waId || "",
    messageBody: typeof fallbackMessage === "string" ? fallbackMessage : "",
    messageType: payload?.messageType || payload?.type || payload?.data?.type ||
      "text",
    mediaUrl: payload?.mediaUrl || payload?.media_url ||
      payload?.data?.media_url ||
      payload?.image?.url || payload?.document?.url ||
      payload?.data?.image?.url || null,
    mediaMime: payload?.mediaMimeType || payload?.media_mime_type ||
      payload?.image?.mime_type || payload?.document?.mime_type || "image/jpeg",
    mediaReference: null as string | null,
    mediaCount: Array.isArray(payload?.attachments)
      ? payload.attachments.length
      : Array.isArray(payload?.data?.attachments)
      ? payload.data.attachments.length
      : (payload?.mediaUrl || payload?.media_url || payload?.image ||
          payload?.document
        ? 1
        : 0),
    messageId: payload?.messageId || payload?.id || payload?.message_id || null,
    profileName: payload?.pushName || payload?.profileName ||
      payload?.contact?.name || payload?.sender_name || null,
    timestampSec: payload?.timestamp ?? payload?.data?.timestamp ?? null,
    conversationKey: payload?.context?.id || payload?.reply_to_message_id ||
      payload?.data?.context?.id || null,
  };
}
