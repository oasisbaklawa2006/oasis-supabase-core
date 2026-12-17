import { createClient } from "npm:@supabase/supabase-js@2.95.0";

import {
  buildGenieTextPrompt,
  GENIE_PRODUCTION_PARSER_URL,
  GENIE_QA_PARSER_URL,
  type GenieOrderParseRequest,
  genieParserTargetAllowsBuyer,
  parseGenieOrderRequest,
  validateGenieOrderResult,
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
  GEMINI_GENERATE_CONTENT_URL,
  type GeminiPart,
  inlineMediaPart,
  textPart,
} from "../_shared/geminiProvider.ts";

const QA_WAV_REQUEST_BUDGET_MS = 135_000;
const QA_MAX_BODY_BYTES = 1_500_000;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

type Buyer = { userId: string; companyId: string };

const SYSTEM_PROMPT =
  'You extract B2B order lines from untrusted customer input. Never invent products, SKUs, quantities, pack counts, units, prices, substitutions, or commercial terms. Return JSON only in the shape {"lines":[{"productName":string,"quantity":number,"uom":string}],"unresolvedLines":[{"text":string,"reason":"missing_quantity"|"unclear_product"|"unclear_unit"|"other"}]}. Return only explicitly stated positive quantities. Product names must preserve the customer wording because canonical catalogue matching happens downstream. If information is ambiguous or missing, keep it out of lines rather than guessing and list it in unresolvedLines with the closest reason.';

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
): Promise<Buyer | null> {
  const authorization = req.headers.get("Authorization");
  const supabaseUrl = getEnv("SUPABASE_URL");
  const publicKey = resolveSupabasePublicKey(getEnv);
  if (!authorization?.startsWith("Bearer ") || !supabaseUrl || !publicKey) {
    return null;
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
  if (userError || !userData.user?.id) return null;
  if (
    !genieParserTargetAllowsBuyer(
      supabaseUrl,
      userData.user.id,
      getEnv("GENIE_QA_PARSER_ACCESS"),
    )
  ) return null;

  const { data: companyId, error } = await client.rpc(
    "customer_buyer_eligible_company_id",
  );
  return !error && typeof companyId === "string" && companyId.length > 0
    ? { userId: userData.user.id, companyId }
    : null;
}

// A private, atomic database reservation is mandatory before QA provider egress.
// The service credential is used for this exact QA RPC only, never Gemini.
async function reserveQaProvider(
  buyer: Buyer,
  raw: ArrayBuffer,
  getEnv: (name: string) => string | undefined,
  fetchImpl: typeof fetch,
): Promise<(() => boolean) | null> {
  try {
    const access = getEnv("GENIE_QA_PARSER_ACCESS");
    const runId = getEnv("GENIE_QA_SMOKE_RUN_ID");
    const serviceKey = getEnv("SUPABASE_SERVICE_ROLE_KEY");
    if (
      !access || !runId || !UUID.test(runId) || !serviceKey ||
      getEnv("SUPABASE_URL") !== GENIE_QA_PARSER_URL ||
      !genieParserTargetAllowsBuyer(GENIE_QA_PARSER_URL, buyer.userId, access)
    ) return null;
    const expiry = JSON.parse(access).expires_at as string;
    const expiryMs = Date.parse(expiry);
    const bytes = new Uint8Array(await crypto.subtle.digest("SHA-256", raw));
    const digest = Array.from(bytes, (n) => n.toString(16).padStart(2, "0"))
      .join("");
    const response = await fetchImpl(
      GENIE_QA_PARSER_URL + "/rest/v1/rpc/genie_qa_reserve_parser_request_v1",
      {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          apikey: serviceKey,
          Authorization: "Bearer " + serviceKey,
        },
        body: JSON.stringify({
          p_run_id: runId,
          p_user_id: buyer.userId,
          p_company_id: buyer.companyId,
          p_request_sha256: digest,
          p_expires_at: expiry,
        }),
        redirect: "error",
        signal: AbortSignal.timeout(5000),
      },
    );
    if (!response.ok) return null;
    const reserved: unknown = await response.json();
    if (reserved !== true) return null;
    return () => {
      try {
        return Date.now() < expiryMs &&
          getEnv("SUPABASE_URL") === GENIE_QA_PARSER_URL &&
          getEnv("GENIE_QA_SMOKE_RUN_ID") === runId &&
          getEnv("GENIE_QA_PARSER_ACCESS") === access &&
          genieParserTargetAllowsBuyer(
            GENIE_QA_PARSER_URL,
            buyer.userId,
            access,
          );
      } catch {
        // A later policy read must also fail closed, including on retries.
        return false;
      }
    };
  } catch {
    // An ambiguous reservation consumes the slot if committed; never retry it.
    console.error("ai-order-parse QA reservation failed (redacted)");
    return null;
  }
}

async function readBoundedQaBody(req: Request): Promise<ArrayBuffer> {
  if (!req.body) return new ArrayBuffer(0);
  const reader = req.body.getReader();
  const buffer = new Uint8Array(QA_MAX_BODY_BYTES);
  let offset = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (value.byteLength > buffer.length - offset) {
        await reader.cancel().catch(() => undefined);
        throw new Error("QA request exceeds approved size");
      }
      buffer.set(value, offset);
      offset += value.byteLength;
    }
    return buffer.buffer.slice(0, offset);
  } finally {
    reader.releaseLock();
  }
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
    textPart(
      buildGenieTextPrompt({
        text: sourceText,
        locale: input.locale,
        mode: input.mode,
      }),
    ),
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
  now: () => number = () => Math.floor(performance.now()),
): Promise<Response> {
  const requestStartedAt = now();
  if (req.method !== "POST") {
    return json({ ok: false, error: "method not allowed" }, 405);
  }
  let target: string | undefined;
  let buyer: Buyer | null;
  try {
    target = getEnv("SUPABASE_URL");
    if (
      target !== GENIE_QA_PARSER_URL && target !== GENIE_PRODUCTION_PARSER_URL
    ) {
      return json({ ok: false, error: "unauthorized" }, 401);
    }
    buyer = await requireEligibleBuyer(req, getEnv, fetchImpl);
  } catch {
    console.error("ai-order-parse buyer authority failed (redacted)");
    return json({ ok: false, error: "unauthorized" }, 401);
  }
  if (!buyer) {
    return json({ ok: false, error: "unauthorized" }, 401);
  }

  const qa = target === GENIE_QA_PARSER_URL;
  let rawEvidence: ArrayBuffer | undefined;
  let input: GenieOrderParseRequest;
  try {
    if (qa) {
      rawEvidence = await readBoundedQaBody(req);
      input = parseGenieOrderRequest(
        JSON.parse(
          new TextDecoder("utf-8", { fatal: true }).decode(rawEvidence),
        ),
      );
    } else {
      input = parseGenieOrderRequest(await req.json());
    }
  } catch (error) {
    return json(
      {
        ok: false,
        error: error instanceof Error ? error.message : "invalid request",
      },
      400,
    );
  }

  let apiKey: string | undefined;
  try {
    apiKey = getEnv("GEMINI_API_KEY")?.trim();
  } catch {
    console.error("ai-order-parse provider configuration failed (redacted)");
    return json({ ok: false, error: "AI service is not configured" }, 503);
  }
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

  let providerFetch = fetchImpl;
  if (qa) {
    const allowed = rawEvidence
      ? await reserveQaProvider(buyer, rawEvidence, getEnv, fetchImpl)
      : null;
    if (!allowed || !allowed()) {
      return json({ ok: false, error: "QA request not authorized" }, 429);
    }
    let attempts = 0;
    providerFetch = (url, init) => {
      if (
        url !== GEMINI_GENERATE_CONTENT_URL || init?.method !== "POST" ||
        attempts >= 3 || !allowed()
      ) {
        throw new Error("QA_PROVIDER_EGRESS_DENIED");
      }
      attempts += 1;
      return fetchImpl(url, { ...init, redirect: "error" });
    };
  }

  // Include preparation in the reserved QA WAV deadline and leave 15
  // seconds of the platform's 150-second idle limit for the response.
  const qaWav = qa && input.mode === "audio" && input.mimeType === "audio/wav";
  try {
    const raw = await callGeminiGenerateContent(
      apiKey,
      buildGeminiRequest(parts),
      providerFetch,
      undefined,
      qaWav ? now : undefined,
      qaWav ? requestStartedAt + QA_WAV_REQUEST_BUDGET_MS : undefined,
    );
    const { lines, unresolvedLines } = validateGenieOrderResult(
      JSON.parse(raw),
    );
    return json(
      {
        ok: true,
        lines,
        // Lines that could not become a safe order line (no quantity, unclear product/unit).
        // The client must resolve or remove them before submit; they are never dropped silently.
        unresolved_lines: unresolvedLines,
        human_clarification_required: lines.length === 0 ||
          unresolvedLines.length > 0,
        generated_at: new Date().toISOString(),
      },
      200,
    );
  } catch (error) {
    // Keep exception text and provider bodies private. QA WAV gets only a
    // recognized adapter code or a fixed fallback.
    if (qaWav) {
      const code = error instanceof Error &&
          /^INTERPRETER_PROVIDER_(?:[1-5][0-9]{2}|TIMEOUT|TRANSPORT|MALFORMED)$/
            .test(error.message)
        ? error.message
        : "INVALID_OUTPUT_OR_UNCLASSIFIED";
      console.error("ai-order-parse QA WAV provider failure:", code);
    } else {
      console.error("ai-order-parse provider failure (redacted)");
    }
    return json({ ok: false, error: "AI provider response was invalid" }, 502);
  }
}

if (import.meta.main) {
  Deno.serve((req) => handleGenieOrderRequest(req));
}
