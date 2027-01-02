// Receiver for Shiprocket Cargo push events (shipment updates, tracking, POD).
// It only authenticates and stores what arrives. Turning an event into tracking
// or POD records waits for Shiprocket's documented payload schema.

export const STREAMS = ["shipment", "tracking", "pod"] as const;
export type Stream = (typeof STREAMS)[number];

export type StoreEvent = (event: {
  stream: Stream;
  payload: unknown;
  bodySha256: string;
}) => Promise<{ error: { message: string } | null }>;

const MAX_BODY_BYTES = 256 * 1024;

function json(body: unknown, status: number): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

const sha256 = async (value: string): Promise<Uint8Array> =>
  new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value)));

const hex = (bytes: Uint8Array): string =>
  Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");

/** Compares digests so the check takes the same time whatever was sent. */
async function secretMatches(header: string, secret: string): Promise<boolean> {
  // Shiprocket says the value is "sent as Authorization header"; with or without "Bearer " is not stated.
  const provided = header.replace(/^Bearer\s+/i, "").trim();
  const [a, b] = await Promise.all([sha256(provided), sha256(secret)]);
  // Both digests are 32 bytes.
  const diff = a.reduce((acc, byte, i) => acc | (byte ^ (b.at(i) ?? 0)), 0);
  return provided.length > 0 && diff === 0;
}

export async function handleShiprocketCargoWebhook(
  req: Request,
  secret: string,
  store: StoreEvent,
): Promise<Response> {
  if (req.method !== "POST") return json({ ok: false, error: "method_not_allowed" }, 405);

  const last = new URL(req.url).pathname.split("/").filter(Boolean).pop();
  const stream = STREAMS.find((s) => s === last);
  if (!stream) return json({ ok: false, error: "unknown_stream" }, 404);

  if (secret.trim().length < 24) return json({ ok: false, error: "webhook_not_configured" }, 503);
  if (!(await secretMatches(req.headers.get("authorization") ?? "", secret.trim()))) {
    return json({ ok: false, error: "unauthorized" }, 401);
  }

  const body = await req.text().catch(() => "");
  if (!body) return json({ ok: false, error: "empty_body" }, 400);
  if (new TextEncoder().encode(body).length > MAX_BODY_BYTES) {
    return json({ ok: false, error: "payload_too_large" }, 413);
  }
  let payload: unknown;
  try {
    payload = JSON.parse(body);
  } catch {
    return json({ ok: false, error: "invalid_json" }, 400);
  }

  // A 500 tells the sender the event was not kept.
  const { error } = await store({ stream, payload, bodySha256: hex(await sha256(body)) });
  if (error) {
    console.error("[shiprocket-cargo-webhook] store failed:", error.message);
    return json({ ok: false, error: "persist_failed" }, 500);
  }
  return json({ ok: true }, 200);
}
