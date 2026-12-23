/**
 * Case-insensitive, literal email matching.
 *
 * In ILIKE, "_" and "%" are wildcards, and PostgREST also reads "*" as "%".
 * An unescaped address can therefore select someone else's account.
 */
export function ilikeLiteral(value: string): string {
  // "*" cannot be escaped, so it is narrowed to one character; sameEmail decides.
  return value.replace(/[\\%_]/g, "\\$&").replace(/\*/g, "_");
}

/** The final check: keeps only rows whose address is this one, ignoring case. */
export function sameEmail(stored: unknown, email: string): boolean {
  return typeof stored === "string" && stored.trim().toLowerCase() === email.trim().toLowerCase();
}
