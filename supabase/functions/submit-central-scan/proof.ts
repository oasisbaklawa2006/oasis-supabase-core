/** Canonical WA-18 proof fields. PostgreSQL timestamptz retains microseconds. */
function isAsciiDigits(value: string): boolean {
  return value.length > 0 && Array.from(value).every(char => char >= "0" && char <= "9");
}

function validSeconds(value: string): boolean {
  return value.length === 19 && value.charAt(4) === "-" &&
    value.charAt(7) === "-" && value.charAt(10) === "T" &&
    value.charAt(13) === ":" && value.charAt(16) === ":" &&
    isAsciiDigits(value.slice(0, 4) + value.slice(5, 7) + value.slice(8, 10) +
      value.slice(11, 13) + value.slice(14, 16) + value.slice(17, 19));
}

function validOffset(value: string): boolean {
  if (value === "Z") return true;
  return value.length === 6 && (value.startsWith("+") || value.startsWith("-")) &&
    value.charAt(3) === ":" && isAsciiDigits(value.slice(1, 3)) &&
    isAsciiDigits(value.slice(4, 6)) && Number(value.slice(1, 3)) <= 23 &&
    Number(value.slice(4, 6)) <= 59;
}

export function instantMicros(value: unknown): bigint | null {
  // Bound untrusted input before parsing; ISO seconds + optional six digits + offset.
  if (typeof value !== "string" || value.length < 20 || value.length > 32) return null;
  const seconds = value.slice(0, 19);
  if (!validSeconds(seconds)) return null;
  const offsetLength = value.endsWith("Z") ? 1 : 6;
  const offset = value.slice(-offsetLength);
  if (!validOffset(offset)) return null;
  const suffix = value.slice(19, -offsetLength);
  const fraction = suffix.slice(1);
  if (suffix && (!suffix.startsWith(".") || fraction.length > 6 || !isAsciiDigits(fraction))) {
    return null;
  }
  const local = Date.parse(seconds + "Z");
  const epoch = Date.parse(seconds + offset);
  if (!Number.isFinite(local) || !Number.isFinite(epoch) ||
      new Date(local).toISOString().slice(0, 19) !== seconds) return null;
  return BigInt(epoch) * 1000n + BigInt(fraction.padEnd(6, "0"));
}

export function isCanonicalReceipt(value: unknown): value is string {
  return typeof value === "string" && value.length > 0 && value.length <= 510 &&
    Array.from(value).length <= 255 && value === value.trim() &&
    !/^(?:dry[\s_-]*run|(?:mock|fake|synthetic|test[\s_-]*receipt|preview|central-\d+)(?:[\s_-]|$))/i.test(value);
}

/** Deterministic JSON bytes for equal JSON objects, including reordered nested fields.
 * Arrays retain their order. This is a versioned local encoding, not RFC 8785.
 */
export function canonicalIngestBody(key: string, payload: Record<string, unknown>): string {
  return JSON.stringify({ idempotency_key: key, payload }, (_name: string, value: unknown) => {
    if (value === null || typeof value !== "object" || Array.isArray(value)) return value;
    const fields = Object.entries(value);
    fields.sort(([left], [right]) => left < right ? -1 : left > right ? 1 : 0);
    return Object.fromEntries(fields);
  });
}
