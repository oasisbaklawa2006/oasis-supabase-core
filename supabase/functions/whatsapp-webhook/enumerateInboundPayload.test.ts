import {
  enumerateInboundPayloads,
  extractPayloadFields,
  payloadContainsInboundMessages,
} from "./inboundPayloadUtils.ts";

function messageIdFromSingle(payload: unknown): string {
  const root = payload as {
    entry: { changes: { value: { messages: { id: string }[] } }[] }[];
  };
  return root.entry[0].changes[0].value.messages[0].id;
}

Deno.test("payloadContainsInboundMessages detects nested Meta messages", () => {
  const payload = {
    entry: [{
      changes: [
        {
          value: {
            statuses: [{ id: "wamid.FAKE_OUT_1", status: "delivered" }],
          },
        },
        {
          value: {
            messages: [{ id: "wamid.FAKE_IN_1", from: "000000000000" }],
          },
        },
      ],
    }],
  };
  if (!payloadContainsInboundMessages(payload)) {
    throw new Error("expected inbound detection");
  }
});

Deno.test("enumerateInboundPayloads isolates each entry/change/message for extractPayloadFields", () => {
  const payload = {
    object: "whatsapp_business_account",
    entry: [
      {
        id: "ENTRY_A",
        changes: [{
          field: "messages",
          value: {
            messages: [
              {
                id: "wamid.FAKE_IN_A1",
                from: "000000000001",
                text: { body: "alpha" },
              },
            ],
            contacts: [{ wa_id: "000000000001", profile: { name: "A" } }],
            statuses: [{ id: "wamid.FAKE_OUT_A", status: "sent" }],
          },
        }],
      },
      {
        id: "ENTRY_B",
        changes: [
          {
            value: {
              statuses: [{ id: "wamid.FAKE_OUT_B", status: "delivered" }],
            },
          },
          {
            value: {
              messages: [
                {
                  id: "wamid.FAKE_IN_B1",
                  from: "000000000002",
                  text: { body: "bravo-one" },
                },
                {
                  id: "wamid.FAKE_IN_B2",
                  from: "000000000002",
                  text: { body: "bravo-two" },
                },
              ],
              contacts: [{ wa_id: "000000000002", profile: { name: "B" } }],
            },
          },
        ],
      },
    ],
  };

  const singles = enumerateInboundPayloads(payload);
  if (singles.length !== 3) {
    throw new Error(`expected 3 singles, got ${singles.length}`);
  }

  const ids = singles.map(messageIdFromSingle);
  if (ids.join(",") !== "wamid.FAKE_IN_A1,wamid.FAKE_IN_B1,wamid.FAKE_IN_B2") {
    throw new Error(`unexpected message order: ${ids.join(",")}`);
  }

  for (const single of singles) {
    const root = single as { entry: unknown[] };
    if (root.entry.length !== 1) {
      throw new Error("synthetic payload must contain exactly one entry");
    }
    const entry = root.entry[0] as {
      changes: { value: Record<string, unknown> }[];
    };
    if (entry.changes.length !== 1) {
      throw new Error("synthetic payload must contain exactly one change");
    }
    const value = entry.changes[0].value;
    if (!Array.isArray(value.messages) || value.messages.length !== 1) {
      throw new Error("synthetic payload must contain exactly one message");
    }
    if (Array.isArray(value.statuses)) {
      throw new Error(
        "statuses must be stripped from inbound-only synthetic payloads",
      );
    }
  }
});

Deno.test("enumerateInboundPayloads never inherits another sender's contact profile", () => {
  const payload = {
    entry: [{
      changes: [{
        value: {
          messages: [
            {
              id: "wamid.FAKE_A",
              from: "000000000001",
              text: { body: "alpha" },
            },
            {
              id: "wamid.FAKE_B",
              from: "000000000002",
              text: { body: "bravo" },
            },
          ],
          contacts: [
            { wa_id: "000000000001", profile: { name: "Sender A" } },
            { wa_id: "000000000003", profile: { name: "Unrelated C" } },
          ],
        },
      }],
    }],
  };
  const slices = enumerateInboundPayloads(payload);
  if (slices.length !== 2) throw new Error("expected two isolated messages");
  const contactsFor = (s: unknown) =>
    (s as {
      entry: { changes: { value: { contacts: { wa_id: string }[] } }[] }[];
    }).entry[0].changes[0].value.contacts;
  const a = contactsFor(slices[0]);
  const b = contactsFor(slices[1]);
  if (a.length !== 1 || a[0].wa_id !== "000000000001") {
    throw new Error("sender A's matching contact not preserved");
  }
  if (b.length !== 0) {
    throw new Error("sender B inherited unrelated sender profile metadata");
  }
});

Deno.test("nested Meta and MSG91 audio-only messages retain media evidence", () => {
  const meta = extractPayloadFields({
    entry: [{
      changes: [{
        value: {
          messages: [{
            from: "910000000000",
            id: "audio-1",
            type: "audio",
            audio: { id: "media-1" },
          }],
        },
      }],
    }],
  });
  const msg91 = extractPayloadFields({
    data: {
      payload: {
        mobile: "910000000000",
        message: {
          audio: { link: "https://example.test/voice", mime_type: "audio/ogg" },
        },
      },
    },
  });
  for (const item of [meta, msg91]) {
    if (
      !item.hasMedia || item.mediaCount !== 1 || item.messageType !== "audio" ||
      item.messageBody !== ""
    ) {
      throw new Error("audio-only payload lost its media evidence");
    }
  }
  if (
    meta.mediaUrl !== null || msg91.mediaUrl !== "https://example.test/voice"
  ) {
    throw new Error("provider media ID must not become a download URL");
  }
});

Deno.test("nested text, image and document are normalized before empty detection", () => {
  const text = extractPayloadFields({
    data: { message: { text: { body: " hello " } } },
  });
  const image = extractPayloadFields({
    message: {
      image: { url: "https://example.test/image", caption: "image caption" },
    },
  });
  const doc = extractPayloadFields({
    payload: {
      message: { document: { id: "doc-1", mime_type: "application/pdf" } },
    },
  });
  if (
    text.messageBody !== "hello" || image.messageBody !== "image caption" ||
    image.messageType !== "image" || !doc.hasMedia ||
    doc.messageType !== "document"
  ) {
    throw new Error("nested content normalization failed");
  }
});

Deno.test("empty or sender-only outer envelope does not hide a nested message", () => {
  for (const payload of [{}, { message: {} }, { mobile: "910000000002" }]) {
    const result = extractPayloadFields({
      payload,
      data: {
        payload: { mobile: "910000000001", message: { text: "nested" } },
      },
    });
    if (
      result.messageBody !== "nested" || result.senderPhone !== "910000000001"
    ) {
      throw new Error("nested envelope was lost");
    }
  }
});

Deno.test("generic media remains available when no typed media is present", () => {
  const result = extractPayloadFields({
    payload: {
      message: { media: { id: "audio-id", mime_type: "audio/ogg" } },
    },
  });
  if (
    !result.hasMedia || result.messageType !== "audio" ||
    result.mediaCount !== 1
  ) {
    throw new Error("generic audio evidence was lost");
  }
});
