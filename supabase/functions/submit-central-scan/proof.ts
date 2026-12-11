/** Canonical WA-18 proof fields. PostgreSQL timestamptz retains microseconds. */
export function instantMicros(value: unknown): bigint | null {
  if (typeof value !== "string") return null;
  const match = /^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.(\d{1,6}))?(Z|[+-]\d{2}:\d{2})$/.exec(value);
  if (!match) return null;
  const [, seconds, fraction = "", offset] = match;
  const local = Date.parse(seconds + "Z");
  const epoch = Date.parse(seconds + offset);
  if (!Number.isFinite(local) || !Number.isFinite(epoch) ||
      new Date(local).toISOString().slice(0, 19) !== seconds) return null;
  return BigInt(epoch) * 1000n + BigInt(fraction.padEnd(6, "0"));
}

export function isCanonicalReceipt(value: unknown): value is string {
  return typeof value === "string" && value.length > 0 && value.length <= 255 &&
    value === value.trim() &&
    !/^(?:dry[\s_-]*run|mock|fake|synthetic|test[\s_-]*receipt|preview|central-\d+)(?:[\s_-]|$)/i.test(value);
}
