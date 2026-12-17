import { parseGenieOrderRequest } from "./genieOrderParse.ts";
import {
  GENIE_MAX_FILE_BASE64_CHARS,
  GENIE_MAX_FILE_BYTES,
  GENIE_MAX_TEXT_CHARS,
} from "./genieRequestLimits.ts";

function rejects(run: () => unknown): boolean {
  try {
    run();
    return false;
  } catch {
    return true;
  }
}

Deno.test("published Genie limits are the documented constants", () => {
  if (GENIE_MAX_TEXT_CHARS !== 12000) throw new Error("text limit changed");
  if (GENIE_MAX_FILE_BASE64_CHARS !== 14680064) {
    throw new Error("base64 limit changed");
  }
  if (GENIE_MAX_FILE_BYTES !== 11010048) {
    throw new Error("decoded byte limit changed");
  }
});

Deno.test("parseGenieOrderRequest enforces exactly the published text limit", () => {
  parseGenieOrderRequest({
    mode: "text",
    text: "a".repeat(GENIE_MAX_TEXT_CHARS),
  });
  if (
    !rejects(() =>
      parseGenieOrderRequest({
        mode: "text",
        text: "a".repeat(GENIE_MAX_TEXT_CHARS + 1),
      })
    )
  ) {
    throw new Error("text over the published limit must be rejected");
  }
});

Deno.test("parseGenieOrderRequest rejects file evidence over the published Base64 limit", () => {
  for (const mode of ["audio", "image", "document"] as const) {
    if (
      !rejects(() =>
        parseGenieOrderRequest({
          mode,
          content_base64: "A".repeat(GENIE_MAX_FILE_BASE64_CHARS + 4),
        })
      )
    ) {
      throw new Error(`${mode} evidence over the limit must be rejected`);
    }
  }
});
