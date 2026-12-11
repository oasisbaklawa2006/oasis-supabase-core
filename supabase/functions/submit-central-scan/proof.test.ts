import { assertEquals } from "https://deno.land/std@0.224.0/assert/mod.ts";
import { instantMicros, isCanonicalReceipt } from "./proof.ts";

Deno.test("equivalent timestamp encodings preserve the same microsecond instant", () => {
  const original = instantMicros("2026-12-11T19:00:00.123456Z");
  assertEquals(original, instantMicros("2026-12-11T19:00:00.123456+00:00"));
  assertEquals(original, instantMicros("2026-12-12T00:30:00.123456+05:30"));
  assertEquals(instantMicros("2026-12-11T19:00:00Z"), instantMicros("2026-12-11T19:00:00.000000+00:00"));
  assertEquals(instantMicros("2026-12-11T19:00:00.123457Z"), original === null ? null : original + 1n);
});

Deno.test("rejects malformed, timezone-free, invalid calendar and overprecision timestamps", () => {
  for (const value of ["2026-02-30T19:00:00Z", "2026-12-11T19:00:00",
    "2026-12-11T19:00:00.1234567Z", "not-a-date", null]) {
    assertEquals(instantMicros(value), null);
  }
});

Deno.test("only canonical non-synthetic receipts can be persisted and compared", () => {
  assertEquals(isCanonicalReceipt("CS-real-001"), true);
  for (const value of ["CS-real-001 ", " CS-real-001", "\tCS-real-001", "dry-run-001",
    "CENTRAL-123", "MOCK-abc", "", " ", null]) {
    assertEquals(isCanonicalReceipt(value), false);
  }
});
