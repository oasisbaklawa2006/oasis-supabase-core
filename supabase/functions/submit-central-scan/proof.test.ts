import { assertEquals } from "https://deno.land/std@0.224.0/assert/mod.ts";
import { canonicalIngestBody, instantMicros, isCanonicalReceipt } from "./proof.ts";

Deno.test("equivalent timestamp encodings preserve the same microsecond instant", () => {
  const original = BigInt(Date.UTC(2026, 11, 11, 19, 0, 0)) * 1000n + 123456n;
  assertEquals(instantMicros("2026-12-11T19:00:00.123456Z"), original);
  assertEquals(original, instantMicros("2026-12-11T19:00:00.123456+00:00"));
  assertEquals(original, instantMicros("2026-12-12T00:30:00.123456+05:30"));
  assertEquals(instantMicros("2026-12-11T19:00:00Z"), instantMicros("2026-12-11T19:00:00.000000+00:00"));
  assertEquals(instantMicros("2026-12-11T19:00:00.123457Z"), original + 1n);
});

Deno.test("rejects malformed, timezone-free, invalid calendar and overprecision timestamps", () => {
  for (const value of ["2026-02-30T19:00:00Z", "2026-12-11T19:00:00",
    "2026-12-11T19:00:00.1234567Z", "infinity", "-infinity", "not-a-date", null]) {
    assertEquals(instantMicros(value), null);
  }
});

Deno.test("only canonical non-synthetic receipts can be persisted and compared", () => {
  assertEquals(isCanonicalReceipt("CS-real-001"), true);
  for (const value of ["CS-real-001 ", " CS-real-001", "\tCS-real-001", "dry-run-001",
    "CENTRAL-123", "MOCK-abc", "\u2003CS-real-001", "CS-real-001\uFEFF", "dry\u2003run-1", "", " ", null]) {
    assertEquals(isCanonicalReceipt(value), false);
  }
});

Deno.test("bounded ISO parsing rejects adversarial and noncanonical timestamp input", () => {
  for (const value of [
    "2026-12-11T19:00:00." + "9".repeat(100_000) + "Z",
    "2026-12-11T19:00:00.Z", "2026-12-11T19:00:00+24:00",
    "2026-12-11T19:00:00+00:60", "2026-12-11T19:00:00+0000",
    "2026-12-11T19:00:00Z\n", "2026-12-11 19:00:00Z",
    "2026-12-11T24:00:00Z", "2026-12-11T19:00:00.１２Z",
    "2026-12-11T19:00:00.123456-05:30Z",
  ]) {
    assertEquals(instantMicros(value), null);
  }
  assertEquals(instantMicros("1970-01-01T00:00:00.000001Z"), 1n);
  assertEquals(instantMicros("1969-12-31T23:59:59.999999Z"), -1n);
  assertEquals(instantMicros("2026-12-11T13:30:00.1-05:30"),
    instantMicros("2026-12-11T19:00:00.100000Z"));
});

Deno.test("canonical ingest bytes are stable for reordered JSON object fields", () => {
  const first = canonicalIngestBody("key", { z: 1, a: { y: true, x: [2, 1] } });
  const replay = canonicalIngestBody("key", { a: { x: [2, 1], y: true }, z: 1 });
  assertEquals(first, '{"idempotency_key":"key","payload":{"a":{"x":[2,1],"y":true},"z":1}}');
  assertEquals(replay, first);
});
