import {
  extractPayloadFields,
  isEmptyInbound,
  normalizeMetaMessageContent,
} from "./inboundContent.ts";

function metaPayload(message: Record<string, unknown>) {
  return {
    object: "whatsapp_business_account",
    entry: [{
      changes: [{
        field: "messages",
        value: {
          messages: [{
            id: "wamid.FAKE_IN",
            from: "910000000001",
            timestamp: "1700000000",
            ...message,
          }],
          contacts: [{ wa_id: "910000000001", profile: { name: "Fixture" } }],
        },
      }],
    }],
  };
}

function assertEquals<T>(actual: T, expected: T, label: string) {
  if (JSON.stringify(actual) !== JSON.stringify(expected)) {
    throw new Error(
      `${label}: expected ${JSON.stringify(expected)}, got ${
        JSON.stringify(actual)
      }`,
    );
  }
}

Deno.test("nested audio-only message is not empty (media id is content)", () => {
  const f = extractPayloadFields(
    metaPayload({
      type: "audio",
      audio: {
        id: "MEDIA_AUDIO_1",
        mime_type: "audio/ogg; codecs=opus",
        voice: true,
      },
    }),
  );
  assertEquals(f.messageBody, "", "audio carries no text");
  assertEquals(f.mediaUrl, null, "audio is not downloaded inline");
  assertEquals(f.mediaReference, "MEDIA_AUDIO_1", "audio media id");
  assertEquals(
    f.mediaMime,
    "audio/ogg; codecs=opus",
    "audio mime preserved, not the image default",
  );
  assertEquals(f.mediaCount, 1, "audio counts as one attachment");
  assertEquals(isEmptyInbound(f), false, "audio-only is not an empty message");
});

Deno.test("nested text body is read from text.body", () => {
  const f = extractPayloadFields(
    metaPayload({ type: "text", text: { body: "10 kg kaju katli" } }),
  );
  assertEquals(f.messageBody, "10 kg kaju katli", "text body");
  assertEquals(isEmptyInbound(f), false, "text is not empty");
});

Deno.test("nested image caption and id-only image are content", () => {
  const f = extractPayloadFields(
    metaPayload({
      type: "image",
      image: {
        id: "MEDIA_IMG_1",
        mime_type: "image/jpeg",
        caption: "PO attached",
      },
    }),
  );
  assertEquals(f.messageBody, "PO attached", "caption nested in image");
  assertEquals(f.mediaReference, "MEDIA_IMG_1", "image id");
  assertEquals(isEmptyInbound(f), false, "captioned image is not empty");
  const idOnly = extractPayloadFields(
    metaPayload({
      type: "image",
      image: { id: "MEDIA_IMG_2", mime_type: "image/png" },
    }),
  );
  assertEquals(isEmptyInbound(idOnly), false, "id-only image is not empty");
});

Deno.test("nested document caption, link and mime are preserved", () => {
  const f = extractPayloadFields(
    metaPayload({
      type: "document",
      document: {
        link: "https://example.invalid/po.pdf",
        mime_type: "application/pdf",
        caption: "PO 17",
      },
    }),
  );
  assertEquals(f.messageBody, "PO 17", "document caption");
  assertEquals(
    f.mediaUrl,
    "https://example.invalid/po.pdf",
    "document link is the inline URL",
  );
  assertEquals(f.mediaMime, "application/pdf", "document mime");
  assertEquals(isEmptyInbound(f), false, "document is not empty");
});

Deno.test("a genuinely empty or noise-only message is still empty", () => {
  const empty = extractPayloadFields(
    metaPayload({ type: "text", text: { body: "" } }),
  );
  assertEquals(isEmptyInbound(empty), true, "blank text is empty");
  const bare = extractPayloadFields(metaPayload({ type: "audio" }));
  assertEquals(
    isEmptyInbound(bare),
    true,
    "audio type with no media object is empty",
  );
  const reaction = extractPayloadFields(
    metaPayload({ type: "reaction", reaction: { emoji: "x" } }),
  );
  assertEquals(isEmptyInbound(reaction), true, "reaction has no content");
});

Deno.test("legacy flat and MSG91 shapes are unchanged", () => {
  const flat = extractPayloadFields({ from: "910000000002", body: "hello" });
  assertEquals(flat.messageBody, "hello", "flat body");
  assertEquals(flat.mediaReference, null, "no media reference in flat shape");
  const m91 = extractPayloadFields({
    payload: {
      mobile: "910000000003",
      message: {
        type: "image",
        media: {
          url: "https://example.invalid/a.jpg",
          mime_type: "image/png",
          caption: "c",
        },
      },
    },
  });
  assertEquals(
    m91.mediaUrl,
    "https://example.invalid/a.jpg",
    "msg91 media url",
  );
  assertEquals(m91.messageBody, "c", "msg91 caption");
});

Deno.test("normalizeMetaMessageContent prefers the declared media type", () => {
  const n = normalizeMetaMessageContent({
    type: "document",
    image: { id: "I" },
    document: { id: "D", caption: "cap" },
  });
  assertEquals(n.mediaKind, "document", "declared type wins");
  assertEquals(n.mediaReference, "D", "reference from declared media");
});
