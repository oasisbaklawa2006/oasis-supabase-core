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

type RowPage<T> = { data: T[] | null; error: { message: string } | null };

const PAGE_SIZE = 100;
const MAX_PAGES = 50;

/**
 * Reads every page of the ilike prefilter before keeping exact rows, so near matches
 * cannot push the exact address past a row limit. The query must have a total order.
 */
export async function fetchExactEmailRows<T>(
  page: (from: number, to: number) => PromiseLike<RowPage<T>>,
  emailOf: (row: T) => unknown,
  email: string,
): Promise<{ data: T[]; error: { message: string } | null }> {
  const exact: T[] = [];
  for (let index = 0; index < MAX_PAGES; index++) {
    const { data, error } = await page(index * PAGE_SIZE, (index + 1) * PAGE_SIZE - 1);
    if (error) return { data: [], error };
    exact.push(...(data ?? []).filter((row) => sameEmail(emailOf(row), email)));
    if ((data?.length ?? 0) < PAGE_SIZE) return { data: exact, error: null };
  }
  return { data: [], error: { message: "too many near matches" } };
}
