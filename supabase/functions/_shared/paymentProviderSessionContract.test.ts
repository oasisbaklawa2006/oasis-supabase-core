import {
  isPaymentIdempotencyKey,
  type PaymentQuoteAuthority,
  validatePaymentQuote,
} from "./paymentProviderSessionContract.ts";

const start = Date.parse("2026-12-09T10:00:00Z");
const ttl = 30 * 60_000;
const quote: PaymentQuoteAuthority = {
  issuedAt: new Date(start).toISOString(),
  expiresAt: new Date(start + ttl).toISOString(),
  fingerprint: "a".repeat(32),
  currency: "INR",
  amountMinor: 390600,
};

function equal(actual: unknown, expected: unknown) {
  if (actual !== expected) throw new Error(`Expected ${expected}, received ${actual}`);
}

Deno.test("payment keys are bounded and reject whitespace without normalization", () => {
  equal(isPaymentIdempotencyKey("buyer-payment-001"), true);
  for (const key of [null, "", "too-short", " buyer-payment-001", "buyer-payment-001\n", "a".repeat(129)]) {
    equal(isPaymentIdempotencyKey(key), false);
  }
});

Deno.test("payment quotes expire at the exact thirty-minute boundary", () => {
  equal(validatePaymentQuote(quote, quote, start + ttl - 1), "valid");
  equal(validatePaymentQuote(quote, quote, start + ttl), "quote_expired");
});

Deno.test("payment quote verification rejects changed prices and fingerprints", () => {
  equal(validatePaymentQuote(quote, { ...quote, amountMinor: 1 }, start), "quote_changed");
  equal(validatePaymentQuote(quote, { ...quote, fingerprint: "b".repeat(32) }, start), "quote_changed");
});

Deno.test("payment quote verification fails closed on malformed or overlong authority", () => {
  equal(validatePaymentQuote(quote, quote, NaN), "authority_unavailable");
  equal(validatePaymentQuote({ ...quote, expiresAt: "invalid" }, quote, start), "authority_unavailable");
  equal(validatePaymentQuote({ ...quote, expiresAt: new Date(start + ttl + 1).toISOString() }, quote, start), "authority_unavailable");
});

Deno.test("payment quote verification rejects runtime currency mismatches", () => {
  const invalidCurrency = "USD" as unknown as PaymentQuoteAuthority["currency"];
  equal(validatePaymentQuote({ ...quote, currency: invalidCurrency }, quote, start), "authority_unavailable");
  equal(validatePaymentQuote(quote, { ...quote, currency: invalidCurrency }, start), "quote_changed");
});
