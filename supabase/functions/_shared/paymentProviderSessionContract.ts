// Internal contract only. A future Edge entry point must bind the authenticated
// buyer and reserve a session atomically in Core before calling the adapter.
export interface PaymentQuoteAuthority {
  issuedAt: string;
  expiresAt: string;
  fingerprint: string;
  amountMinor: number;
  currency: "INR";
}

export interface QaEasebuzzSessionAdapter {
  createSession(input: {
    reservationId: string;
    correlationId: string;
    amountMinor: number;
    currency: "INR";
  }): Promise<{ providerSessionId: string }>;
}

const QUOTE_TTL_MS = 30 * 60_000;

// Runtime input may come from an untyped JSON or provider boundary.
function isInrCurrency(value: unknown): value is "INR" {
  return value === "INR";
}

export function isPaymentIdempotencyKey(value: unknown): value is string {
  return typeof value === "string" && /^[A-Za-z0-9._-]{16,128}$/.test(value);
}

export function validatePaymentQuote(
  issued: PaymentQuoteAuthority,
  current: Pick<PaymentQuoteAuthority, "fingerprint" | "amountMinor" | "currency">,
  now: number,
): "valid" | "quote_expired" | "quote_changed" | "authority_unavailable" {
  const start = Date.parse(issued.issuedAt);
  const expiry = Date.parse(issued.expiresAt);
  if (!Number.isFinite(now) || !Number.isFinite(start) || !Number.isFinite(expiry) ||
      now < start || expiry <= start || expiry - start > QUOTE_TTL_MS ||
      !/^[a-f0-9]{32}$/.test(issued.fingerprint) ||
      !Number.isSafeInteger(issued.amountMinor) || issued.amountMinor <= 0 ||
      !isInrCurrency(issued.currency)) return "authority_unavailable";
  if (now >= expiry) return "quote_expired";
  if (current.fingerprint !== issued.fingerprint || current.amountMinor !== issued.amountMinor ||
      !isInrCurrency(current.currency)) return "quote_changed";
  return "valid";
}
