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
  GEMINI_GENERATE_CONTENT_URL,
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

const QA_URL = "https://skhpmltfjgqitkmclb.supabase.co";
const MAX_QA_BODY_BYTES = 1_500_000;
const QA_ATTEMPTS_PER_SLOT = 3;

type BuyerAuthority = {
  userId: string;
  companyId: string;
  qaExpiry: string | null;
};

async function requireEligibleBuyer(
  req: Request,
  getEnv: (name: string) => string | undefined,
  fetchImpl: typeof fetch,
): Promise<BuyerAuthority | null> {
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
  const access = getEnv("GENIE_QA_PARSER_ACCESS");
  if (
    !genieParserTargetAllowsBuyer(
      supabaseUrl,
      userData.user.id,
      access,
    )
  ) return null;

  const { data: companyId, error } = await client.rpc(
    "customer_buyer_eligible_company_id",
  );
  if (error || typeof companyId !== "string" || !companyId) return null;
  return {
    userId: userData.user.id,
    companyId,
    // The QA policy has already passed the strict shape and expiry checks.
    qaExpiry: supabaseUrl === QA_URL ? JSON.parse(access!).expires_at : null,
  };
}

// Burn all three permitted upstream attempts on reservation, even on failure.
async function reserveQaBudget(
  authority: BuyerAuthority,
  rawBody: string,
  getEnv: (name: string) => string | undefined,
  fetchImpl: typeof fetch,
): Promise<boolean> {
  const runId = getEnv("GENIE_QA_PARSER_BUDGET_RUN");
  const key = getEnv("SUPABASE_SERVICE_ROLE_KEY");
  const expiry = authority.qaExpiry;
  if (
    getEnv("SUPABASE_URL") !== QA_URL || !runId ||
    !/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(runId) ||
    !key || !expiry || Date.now() >= Date.parse(expiry)
  ) return false;
  try {
    const bytes = new TextEncoder().encode(rawBody);
    if (bytes.length > MAX_QA_BODY_BYTES) return false;
    const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
    const sha256 = Array.from(digest, (b) => b.toString(16).padStart(2, "0"))
      .join("");
    const result = await fetchImpl(
      QA_URL + "/rest/v1/rpc/reserve_genie_qa_parser_attempts_v1",
      {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          apikey: key,
          Authorization: "Bearer " + key,
        },
        body: JSON.stringify({
          p_run_id: runId,
          p_user_id: authority.userId,
          p_company_id: authority.companyId,
          p_payload_sha256: sha256,
          p_expires_at: expiry,
        }),
        redirect: "error",
        signal: AbortSignal.timeout(10_000),
      },
    );
    return result.status === 200 && await result.json() === true &&
      Date.now() < Date.parse(expiry);
  } catch {
    return false;
  }
}

// Local per-reservation limit supplements the durable global six-slot ledger.
function qaReservedFetch(
  expiry: string,
  fetchImpl: typeof fetch,
): typeof fetch {
  let attempts = 0;
  return (input, init) => {
    if (
      typeof input !== "string" || input !== GEMINI_GENERATE_CONTENT_URL ||
      init?.method !== "POST" || Date.now() >= Date.parse(expiry) ||
      attempts >= QA_ATTEMPTS_PER_SLOT
    ) return Promise.reject(new Error("QA_PROVIDER_ATTEMPT_DENIED"));
    attempts += 1;
    return fetchImpl(input, { ...init, redirect: "error" });
  };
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
  const authority = await requireEligibleBuyer(req, getEnv, fetchImpl);
  if (!authority) {
    return json({ ok: false, error: "unauthorized" }, 401);
  }

  let input: GenieOrderParseRequest;
  let qaBody = "";
  try {
    if (authority.qaExpiry !== null) {
      qaBody = await req.text();
      if (new TextEncoder().encode(qaBody).length > MAX_QA_BODY_BYTES) {
        return json({ ok: false, error: "QA evidence too large" }, 400);
      }
      input = parseGenieOrderRequest(JSON.parse(qaBody));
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

  let providerFetch = fetchImpl;
  if (authority.qaExpiry !== null) {
    if (!(await reserveQaBudget(authority, qaBody, getEnv, fetchImpl))) {
      return json({ ok: false, error: "QA request not approved" }, 403);
    }
    providerFetch = qaReservedFetch(authority.qaExpiry, fetchImpl);
  }

  try {
    const raw = await callGeminiGenerateContent(
      apiKey,
      buildGeminiRequest(parts),
      providerFetch,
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
