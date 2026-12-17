/**
 * Genie request limits, published as constants so clients (oasis-baklawa `genie-intake`) mirror them
 * exactly. They restate the limits enforced by `parseGenieOrderRequest` in genieOrderParse.ts; the
 * boundary tests in genieRequestLimits.test.ts fail if the two ever diverge.
 *
 * - text / transcript: at most 12,000 characters (UTF-16 code units, as measured by String.length).
 * - file evidence: at most 14 MiB of Base64 text (14,680,064 characters), i.e. at most 11,010,048
 *   decoded bytes (Base64 expands 3 bytes to 4 characters).
 */
export const GENIE_MAX_TEXT_CHARS = 12000;
export const GENIE_MAX_FILE_BASE64_CHARS = 14 * 1024 * 1024;
export const GENIE_MAX_FILE_BYTES =
  Math.floor(GENIE_MAX_FILE_BASE64_CHARS / 4) * 3;
