// AI clean-up of one real product photo for AI Studio.
//
// Only light, background, noise, colour cast and exposure may change: never the product, its packaging, text or logo.
// The model cannot prove that, so the result goes back to the person who asked, who compares both photos and submits
// the result for media review. Nothing is saved here. There is no free-text instruction, because it could ask for a
// changed product.
//
// Order: check the request, hold the worst-case cost, make ONE paid call, charge for verified usage. No retry.
// The provider and the ledger are injected, so all of this is testable offline.

const OPERATIONS = {
  lighting_balance: "Even out the lighting so the product is clearly visible.",
  background_cleanup:
    "Remove dust, crumbs, stains and clutter around the product. Keep the same surface and setting.",
  noise_reduction: "Reduce camera noise and grain.",
  color_cast_correction:
    "Correct a colour cast from the lights so that white looks white.",
  exposure_normalization: "Correct an over-exposed or under-exposed photo.",
} as const;
type Operation = keyof typeof OPERATIONS;

const RULES =
  `Edit this photo of a real food product that customers will order from.
Make only the changes listed. The product must stay exactly as photographed: the same number of pieces, shapes, sizes, arrangement, toppings, fillings and true colours.
Keep all packaging, labels, printed text, prices, logos and artwork exactly as they are, letter for letter. If any text is hard to read, leave it as it is.
Do not add, remove, move, replace or invent anything. Do not crop, rotate or change the angle. Do not add text or a watermark.
Changes:`;

export const MAX_PHOTO_BYTES = 10 * 1024 * 1024;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export type PhotoRequest = {
  productId: string;
  operations: Operation[];
  bytes: Uint8Array;
  imageBase64: string;
  mimeType: string;
};

export type Reservation =
  | { id: string; model: string; max_output_tokens: number }
  | { refused: "disabled" | "forbidden" | "invalid" | "limit" };

export type Settlement = {
  id: string;
  inputTokens: number | null;
  outputTokens: number | null;
  model: string | null;
  outputSha256: string | null;
  responseId: string | null;
};

/** Why a paid call gave no photo. Holds no key and no image. */
export type ProviderProblem = {
  status: number | null;
  code: string | null;
  detail: string | null;
};

export type PhotoDeps = {
  reserve(request: PhotoRequest, sourceSha256: string): Promise<Reservation>;
  generate(
    model: string,
    body: Record<string, unknown>,
  ): Promise<{ status: number; body: unknown }>;
  settle(
    settlement: Settlement,
  ): Promise<{ status?: string; violation?: string | null }>;
  report?(problem: ProviderProblem): void;
};

export type PhotoResult =
  | { ok: true; mimeType: string; imageBase64: string; model: string }
  | { ok: false; status: number; error: string; providerStatus?: number };

/** The type comes from the bytes, never from what the caller or the model says it is. */
function photoType(bytes: Uint8Array): string | null {
  const starts = (...signature: number[]) =>
    signature.every((byte, index) => bytes.at(index) === byte);
  if (starts(0xff, 0xd8, 0xff)) return "image/jpeg";
  if (starts(0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a)) {
    return "image/png";
  }
  const text = String.fromCharCode(...bytes.subarray(0, 12));
  if (text.startsWith("RIFF") && text.endsWith("WEBP")) return "image/webp";
  return null;
}

function decodePhoto(
  value: unknown,
): { bytes: Uint8Array; mimeType: string } | null {
  if (
    typeof value !== "string" ||
    value.length > Math.ceil(MAX_PHOTO_BYTES / 3) * 4
  ) return null;
  try {
    const bytes = Uint8Array.from(
      atob(value),
      (character) => character.charCodeAt(0),
    );
    const mimeType = photoType(bytes);
    return mimeType ? { bytes, mimeType } : null;
  } catch {
    return null;
  }
}

async function sha256(bytes: Uint8Array): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", bytes as BufferSource);
  return Array.from(
    new Uint8Array(digest),
    (byte) => byte.toString(16).padStart(2, "0"),
  ).join("");
}

const record = (value: unknown): Record<string, unknown> =>
  value && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : {};

const isOperation = (value: unknown): value is Operation =>
  typeof value === "string" && Object.hasOwn(OPERATIONS, value);

/** Null for anything but exactly a product id, a photo and a list of allowed clean-ups. */
export function readPhotoRequest(value: unknown): PhotoRequest | null {
  const input = record(value);
  const { productId, operations, imageBase64 } = input;
  if (
    Object.keys(input).length !== 3 || typeof productId !== "string" ||
    !UUID.test(productId) ||
    !Array.isArray(operations) || operations.length === 0 ||
    !operations.every(isOperation) ||
    new Set(operations).size !== operations.length ||
    typeof imageBase64 !== "string"
  ) return null;
  const photo = decodePhoto(imageBase64);
  return photo ? { productId, operations, imageBase64, ...photo } : null;
}

const OPERATION_TEXT = new Map(Object.entries(OPERATIONS));

function providerBody(request: PhotoRequest): Record<string, unknown> {
  const changes = request.operations.map((operation) =>
    `- ${OPERATION_TEXT.get(operation)}`
  ).join("\n");
  return {
    contents: [{
      role: "user",
      parts: [
        { text: `${RULES}\n${changes}` },
        {
          inlineData: { mimeType: request.mimeType, data: request.imageBase64 },
        },
      ],
    }],
    generationConfig: {
      // Google documents both for an edit; "IMAGE" alone is only shown for upscaling.
      responseModalities: ["TEXT", "IMAGE"],
      imageConfig: { imageSize: "2K" },
      // No maxOutputTokens: this model rejects it. The ledger switches clean-up off if a charge exceeds its hold.
    },
  };
}

function readAnswer(body: unknown) {
  const answer = record(body);
  const usage = record(answer.usageMetadata);
  const count = (value: unknown) =>
    typeof value === "number" && Number.isInteger(value) && value >= 0
      ? value
      : null;
  const input = count(usage.promptTokenCount);
  const output = count(usage.candidatesTokenCount);
  const thoughts = usage.thoughtsTokenCount === undefined
    ? 0
    : count(usage.thoughtsTokenCount);
  const candidate = record(
    Array.isArray(answer.candidates) ? answer.candidates[0] : null,
  );
  const parts = record(candidate.content).parts;
  // Thought images are drafts; the finished photo is the last part that is not one.
  const finished = (Array.isArray(parts) ? parts.map(record) : [])
    .filter((part) => part.thought !== true && part.inlineData)
    .map((part) => record(part.inlineData).data);
  const imageBase64 = candidate.finishReason === "STOP"
    ? finished.at(-1)
    : undefined;
  return {
    verified: input !== null && output !== null && thoughts !== null,
    inputTokens: input,
    outputTokens: output !== null && thoughts !== null
      ? output + thoughts
      : null,
    model: typeof answer.modelVersion === "string" ? answer.modelVersion : null,
    responseId: typeof answer.responseId === "string"
      ? answer.responseId
      : null,
    imageBase64,
    photo: decodePhoto(imageBase64),
  };
}

const REFUSALS = {
  disabled: { status: 503, error: "Photo clean-up is switched off" },
  forbidden: { status: 403, error: "Not allowed" },
  invalid: { status: 400, error: "Invalid request" },
  limit: { status: 429, error: "Photo clean-up limit reached" },
} as const;
const UNAVAILABLE = {
  ok: false,
  status: 503,
  error: "Photo clean-up is unavailable",
} as const;
const FAILED = {
  ok: false,
  status: 502,
  error: "The photo could not be cleaned up",
} as const;

const text = (value: unknown, limit: number) =>
  typeof value === "string" ? value.slice(0, limit) : null;

function problemIn(reply: { status: number; body: unknown }): ProviderProblem {
  const body = record(reply.body);
  const error = record(body.error);
  const first = record(
    Array.isArray(body.candidates) ? body.candidates[0] : null,
  );
  return {
    status: reply.status,
    code: text(error.status, 60) ?? text(first.finishReason, 60) ??
      text(record(body.promptFeedback).blockReason, 60),
    detail: text(error.message, 300),
  };
}

export async function cleanUpPhoto(
  request: PhotoRequest,
  deps: PhotoDeps,
): Promise<PhotoResult> {
  let reservation: Reservation;
  try {
    reservation = await deps.reserve(request, await sha256(request.bytes));
  } catch {
    return UNAVAILABLE;
  }
  if ("refused" in reservation) {
    return { ok: false, ...REFUSALS[reservation.refused] };
  }

  let providerStatus: number | undefined;
  const answer = await deps.generate(
    reservation.model,
    providerBody(request),
  ).then(
    (reply) => {
      providerStatus = reply.status;
      const read = reply.status === 200 ? readAnswer(reply.body) : null;
      if (!read?.photo) deps.report?.(problemIn(reply));
      return read;
    },
    (error: unknown) => {
      deps.report?.({
        status: null,
        code: error instanceof Error ? error.name : null,
        detail: null,
      });
      return null;
    },
  );
  // Without verified usage the ledger keeps the full hold.
  const verified = answer?.verified ? answer : null;
  let settlement;
  try {
    settlement = await deps.settle({
      id: reservation.id,
      inputTokens: verified?.inputTokens ?? null,
      outputTokens: verified?.outputTokens ?? null,
      model: answer?.model ?? null,
      outputSha256: answer?.photo ? await sha256(answer.photo.bytes) : null,
      responseId: answer?.responseId ?? null,
    });
  } catch {
    return UNAVAILABLE;
  }
  if (
    settlement.status !== "settled" || settlement.violation || !answer?.photo ||
    typeof answer.imageBase64 !== "string"
  ) return providerStatus ? { ...FAILED, providerStatus } : FAILED;
  return {
    ok: true,
    mimeType: answer.photo.mimeType,
    imageBase64: answer.imageBase64,
    model: reservation.model,
  };
}
