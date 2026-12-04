import { createClient } from "npm:@supabase/supabase-js@2.95.0";

import {
  buildGenieTextPrompt,
  type GenieOrderParseRequest,
  genieParserTargetAllowsBuyer,
  parseGenieOrderRequest,
  validateGenieOrderLines,
} from "../_shared/genieOrderParse.ts";
import {
  extractXlsxOrderText,
  SpreadsheetExtractionError,
  XLSX_MIME_TYPE,
} from "../_shared/genieSpreadsheetText.ts";
import { resolveSupabasePublicKey } from "../_shared/catalogueAiCopy.ts";
import {
  buildGeminiRequest,
  callGeminiGenerateContent,
  type GeminiPart,
  inlineMediaPart,
  textPart,
} from "../_shared/geminiProvider.ts";

const SYSTEM_PROMPT =
  'You extract B2B order lines from untrusted customer input. Never invent products, SKUs, quantities, pack counts, units, prices, substitutions, or commercial terms. Return JSON only in the shape {"lines":[{"productName":string,"quantity":number,"uom":string}]}. Return only explicitly stated positive quantities. Product names must preserve the customer wording because canonical catalogue matching happens downstream. If information is ambiguous or missing, omit that line rather than guessing.';

function json(body: unknown, status: number) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      "Content-Type": "application/json",
      "Cache-Control": "no-store",
      "X-Content-Type-Options": "nosniff",
    },
  });
}

async function requireEligibleBuyer(
  req: Request,
  getEnv: (name: string) => string | undefined,
  fetchImpl: typeof fetch,
): Promise<boolean> {
  const authorization = req.headers.get("Authorization");
  const supabaseUrl = getEnv("SUPABASE_URL");
  const publicKey = resolveSupabasePublicKey(getEnv);
  if (!authorization?.startsWith("Bearer ") || !supabaseUrl || !publicKey) {
    return false;
  }

  const client = createClient(supabaseUrl, publicKey, {
    global: { headers: { Authorization: authorization }, fetch: fetchImpl },
    auth: {
      persistSession: false,
      autoRefreshToken: false,
      detectSessionInUrl: false,
    },
  });
  const token = authorization.slice(7);
  const { data: userData, error: userError } = await client.auth.getUser(token);
  if (userError || !userData.user?.id) return false;
  if (
    !genieParserTargetAllowsBuyer(
      supabaseUrl,
      userData.user.id,
      getEnv("GENIE_QA_PARSER_ACCESS"),
    )
  ) return false;

  const { data: companyId, error } = await client.rpc(
    "customer_buyer_eligible_company_id",
  );
  return !error && typeof companyId === "string" && companyId.length > 0;
}

function decodeBase64(value: string): Uint8Array {
  const binary = atob(value);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i += 1) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

async function buildProviderParts(
  input: GenieOrderParseRequest,
): Promise<GeminiPart[]> {
  let sourceText = input.text ??
    "Extract only explicit order lines from the attached buyer order evidence.";
  if (input.mode === "document" && input.mimeType === XLSX_MIME_TYPE) {
    // Bounded extraction; raw spreadsheet bytes are never sent to the provider.
    sourceText = await extractXlsxOrderText(decodeBase64(input.contentBase64!));
  }
  const parts: GeminiPart[] = [
    textPart(SYSTEM_PROMPT),
    textPart(buildGenieTextPrompt({ text: sourceText, locale: input.locale })),
  ];

  if (input.mode !== "text" && input.mimeType !== XLSX_MIME_TYPE) {
    if (!input.contentBase64 || !input.mimeType) {
      throw new Error("validated media payload is incomplete");
    }
    parts.push(
      inlineMediaPart(decodeBase64(input.contentBase64), input.mimeType),
    );
  }

  return parts;
}

export async function handleGenieOrderRequest(
  req: Request,
  getEnv: (name: string) => string | undefined = (name) => Deno.env.get(name),
  fetchImpl: typeof fetch = fetch,
): Promise<Response> {
  if (req.method !== "POST") {
    return json({ ok: false, error: "method not allowed" }, 405);
  }
  if (!(await requireEligibleBuyer(req, getEnv, fetchImpl))) {
    return json({ ok: false, error: "unauthorized" }, 401);
  }

  let input: GenieOrderParseRequest;
  try {
    input = parseGenieOrderRequest(await req.json());
  } catch (error) {
    return json(
      {
        ok: false,
        error: error instanceof Error ? error.message : "invalid request",
      },
      400,
    );
  }

  const apiKey = getEnv("GEMINI_API_KEY")?.trim();
  if (!apiKey) {
    return json({ ok: false, error: "AI service is not configured" }, 503);
  }

  let parts: GeminiPart[];
  try {
    parts = await buildProviderParts(input);
  } catch (error) {
    // Spreadsheet problems are the buyer's to fix: precise 400, no provider spend.
    if (error instanceof SpreadsheetExtractionError) {
      return json({ ok: false, error: error.message }, 400);
    }
    console.error("ai-order-parse evidence preparation failure (redacted)");
    return json(
      { ok: false, error: "order evidence could not be prepared" },
      400,
    );
  }

  try {
    const raw = await callGeminiGenerateContent(
      apiKey,
      buildGeminiRequest(parts),
      fetchImpl,
    );
    const lines = validateGenieOrderLines(JSON.parse(raw));
    return json(
      {
        ok: true,
        lines,
        human_clarification_required: lines.length === 0,
        generated_at: new Date().toISOString(),
      },
      200,
    );
  } catch {
    // Provider errors may embed buyer evidence. Keep production logs redacted.
    console.error("ai-order-parse provider failure (redacted)");
    return json({ ok: false, error: "AI provider response was invalid" }, 502);
  }
}

if (import.meta.main) {
  Deno.serve((req) => handleGenieOrderRequest(req));
}
