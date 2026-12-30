/** @file Trusted WhatsApp packet AI worker with governed B2B case orchestration. */
import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import {
  createClient,
  type SupabaseClient,
} from "npm:@supabase/supabase-js@2.95.0";
import {
  downloadGovernedWhatsAppMedia,
  parseGovernedWhatsAppMediaUrl,
  readBoundedResponseBody,
} from "../_shared/whatsappGovernedMediaFetch.ts";
import { sanitizeInterpretResult } from "../whatsapp-content-interpret/sanitize.ts";
import {
  buildGeminiRequest,
  callGeminiGenerateContent,
  GEMINI_MODEL,
  GEMINI_TIMEOUT_MS,
  type GeminiPart,
  type GeminiRequest,
  inlineMediaPart,
  textPart,
} from "../_shared/geminiProvider.ts";
import { trustedServiceRoleAuthorization as sharedTrustedServiceRoleAuthorization } from "../_shared/trustedServiceRoleAuthorization.ts";

export {
  parseGovernedWhatsAppMediaUrl as allowedMediaUrl,
  readBoundedResponseBody as readBoundedBody,
};

const JSON_HEADERS = { "Content-Type": "application/json" };
// Packets up to LEGACY_PACKET_MESSAGES keep the original best-effort media semantics. Larger packets (up to
// MAX_PACKET_MESSAGES) are interpreted only when every media item was retrieved, so none is silently omitted.
const LEGACY_PACKET_MESSAGES = 16;
const MAX_PACKET_MESSAGES = 32;
// The dispatch lease is 120 s and one Gemini call can take up to 90 s, so the sequential media phase is capped at
// 25 s (each fetch is also capped at the time remaining) to keep a packet inside its lease.
const MEDIA_PHASE_BUDGET_MS = 25_000;
const MAX_IMAGE_BYTES = 8 * 1024 * 1024;
const MAX_MEDIA_BYTES = 15 * 1024 * 1024;
const MAX_PACKET_MEDIA_BYTES = 24 * 1024 * 1024;
const MODEL = GEMINI_MODEL;
const PROVIDER = "google-gemini";
const INTERPRETATION_SCHEMA_VERSION = "wa-packet-interpretation/v1";
const PROMPT_POLICY_VERSION = "wa-packet-policy/v3";
const RESOLVER_POLICY_VERSION = "wa-resolver-policy/v1";
const MEDIA_TYPES = new Set(["image", "audio", "video", "document"]);
const ALLOWED_INTENTS = new Set([
  "NEW_ORDER",
  "AMENDMENT",
  "CANCELLATION",
  "ENQUIRY",
  "COMPLAINT",
  "PAYMENT_ADVICE",
  "ACCOUNT_QUERY",
  "DELIVERY_QUERY",
  "SPECIFICATION_QUERY",
  "OTHER",
  "UNCLEAR",
]);
const ALLOWED_DEPARTMENTS = new Set([
  "SALES",
  "FINANCE",
  "QUALITY",
  "DISPATCH",
  "LOGISTICS",
  "PRODUCTION",
  "PACKAGING",
  "OPERATIONS",
  "CUSTOMER_SERVICE",
]);
const ALLOWED_REPLY_CLEARANCE = new Set([
  "EMPLOYEE_REVIEW_REQUIRED",
  "SUBJECT_EXPERT_REVIEW_REQUIRED",
  "MANAGEMENT_APPROVAL_REQUIRED",
  "BLOCKED_INACCURATE_OR_UNSUPPORTED",
  "CLARIFICATION_REQUIRED",
  "SAFE_TO_SEND_AUTOMATICALLY",
]);
const DEFAULT_REPLY_CLEARANCE = "EMPLOYEE_REVIEW_REQUIRED";

const IMAGE_MIME = new Set([
  "image/jpeg",
  "image/png",
  "image/webp",
  "image/gif",
]);
const AUDIO_MIME = new Set([
  "audio/mpeg",
  "audio/mp3",
  "audio/mp4",
  "audio/x-m4a",
  "audio/ogg",
  "audio/wav",
  "audio/x-wav",
  "audio/webm",
]);
const VIDEO_MIME = new Set(["video/mp4", "video/webm", "video/quicktime"]);
const DOCUMENT_MIME = new Set(["application/pdf"]);
const MIME_ALLOWLIST_BY_TYPE = new Map<string, Set<string>>([
  ["image", IMAGE_MIME],
  ["audio", AUDIO_MIME],
  ["video", VIDEO_MIME],
  ["document", DOCUMENT_MIME],
]);

type PacketMessage = {
  provider_message_id: string | null;
  content: string | null;
  message_type: string | null;
  media_url: string | null;
  message_timestamp: string | null;
  packet_sequence: number | null;
};

export type LoadedMessage = {
  providerMessageId: string;
  content: string;
  messageType: string;
  mediaUrl: string;
  timestamp: string;
};

type DispatchLease = {
  id: string;
  packet_id: string;
  packet_revision: number;
  lease_token: string;
  execution_kind: "PACKET" | "CASE_CONTEXT";
  case_id: string | null;
  context_revision: number | null;
};

const respond = (body: Record<string, unknown>, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: JSON_HEADERS });

/** Typed worker execution failure for in-process and HTTP callers. */
export class WorkerRequestError extends Error {
  status: number;
  body: Record<string, unknown>;

  constructor(body: Record<string, unknown>, status: number) {
    super(
      typeof body.error === "string" ? body.error : "WORKER_REQUEST_FAILED",
    );
    this.status = status;
    this.body = body;
  }
}

const safeString = (value: unknown, max: number): string =>
  typeof value === "string" ? value.trim().slice(0, max) : "";

const safeStringArray = (
  value: unknown,
  maxItems: number,
  maxLength: number,
): string[] => {
  if (!Array.isArray(value)) return [];
  return value
    .filter((entry): entry is string => typeof entry === "string")
    .map((entry) => entry.trim().slice(0, maxLength))
    .filter(Boolean)
    .slice(0, maxItems);
};

const systemPrompt =
  `You are the B2B WhatsApp evidence interpreter and decision-support engine for Oasis Baklawa.
Understand the ENTIRE chronological evidence packet before a human decides. Evidence can be clean or badly typed English, Hindi/Devanagari, Roman Hinglish, phonetic spellings, abbreviations, misspellings, photographs, screenshots, handwriting, voice notes, videos, and PDF purchase orders.

Rules:
1. Preserve provenance. Cite provider_message_id for explicit facts and corrections.
2. Understand obvious spelling/transliteration variants, but never invent product, SKU, quantity, unit, price, customer, payment, stock, credit, delivery date, availability or promises.
3. Later explicit corrections supersede earlier conflicting instructions and must be recorded, not silently erased.
4. Read only visible/audible/documented facts. Illegible or unavailable evidence becomes an ambiguity.
5. Distinguish explicit facts from interpreted normalization.
6. Reach a concise B2B conclusion and recommended next HUMAN action. AI creates no commitment.
7. normalized_text must remain useful to downstream catalogue/quantity resolution and contain explicit quantities/corrections only.
8. Classify the business case, not merely whether it resembles an order. Use the narrowest supported intent.
9. Recommend one accountable response department and any contributor departments. This is advisory: never claim a person accepted ownership.
10. Draft a concise customer reply only from supported evidence. Never claim payment verified, stock available, credit approved, production complete, dispatch committed, or a delivery promise unless explicit authoritative evidence is in this packet. Automatic customer sends are decided only by deterministic Core policy after materialization, never by AI reply_clearance alone.
11. reply_clearance and draft_reply are advisory only. They do not grant automatic send authority. Core decides AUTO_SAFE_ACK, AUTO_CLARIFICATION, or HUMAN_OR_DEPARTMENT_REVIEW_REQUIRED from governed outcomes.
12. For mixed-intent packets, choose the primary intent and list contributor departments needed for one consolidated customer response.

Allowed primary/contributor department labels:
SALES, FINANCE, QUALITY, DISPATCH, LOGISTICS, PRODUCTION, PACKAGING, OPERATIONS, CUSTOMER_SERVICE.

Return JSON only:
{
  "normalized_text":"...",
  "extracted_text":"...",
  "language":"...",
  "confidence":0.0,
  "warnings":[],
  "source_kind":"packet",
  "conclusion":{
    "intent":"NEW_ORDER|AMENDMENT|CANCELLATION|ENQUIRY|COMPLAINT|PAYMENT_ADVICE|ACCOUNT_QUERY|DELIVERY_QUERY|SPECIFICATION_QUERY|OTHER|UNCLEAR",
    "summary":"...",
    "explicit_facts":[{"provider_message_id":"...","kind":"...","value":"..."}],
    "order_lines":[{"product_name":"...","sku":"","quantity":null,"unit":"","status":"explicit|interpreted|unclear","evidence_ids":["..."]}],
    "corrections":[{"provider_message_id":"...","supersedes":"...","replacement":"..."}],
    "ambiguities":[],
    "primary_department":"SALES|FINANCE|QUALITY|DISPATCH|LOGISTICS|PRODUCTION|PACKAGING|OPERATIONS|CUSTOMER_SERVICE|",
    "contributor_departments":[],
    "reply_clearance":"EMPLOYEE_REVIEW_REQUIRED|SUBJECT_EXPERT_REVIEW_REQUIRED|MANAGEMENT_APPROVAL_REQUIRED|BLOCKED_INACCURATE_OR_UNSUPPORTED|CLARIFICATION_REQUIRED|SAFE_TO_SEND_AUTOMATICALLY",
    "draft_reply":"...",
    "recommended_action":"...",
    "human_review_required":true,
    "automatic_action_authority":"HUMAN_OR_DEPARTMENT_REVIEW_REQUIRED"
  }
}`;

// skipcq: JS-R1005
export const validateMime = (type: string, mime: string): void => {
  const allowed = MIME_ALLOWLIST_BY_TYPE.get(type);
  if (!allowed) return;
  if (!allowed.has(mime)) {
    throw new Error(`UNSUPPORTED_${type.toUpperCase()}_TYPE`);
  }
};

function maxBytes(type: string): number {
  return type === "image" ? MAX_IMAGE_BYTES : MAX_MEDIA_BYTES;
}

export const handleAsync = <T>(
  maybePromise: PromiseLike<T>,
): Promise<[T, undefined] | [undefined, Error]> =>
  Promise.resolve(maybePromise)
    .then((data): [T, undefined] => [data, undefined])
    .catch((error): [undefined, Error] => [
      undefined,
      error instanceof Error ? error : new Error("ASYNC_TRANSPORT_FAILED"),
    ]);

type PostgrestRpcResponse<T> = {
  data: T;
  error: { message: string } | null;
};

function withDispatchLeaseRpcArgs(
  base: Record<string, unknown>,
  lease?: DispatchLease | null,
): Record<string, unknown> {
  if (!lease) return base;
  return {
    ...base,
    p_job_id: lease.id,
    p_lease_token: lease.lease_token,
    p_packet_revision: lease.packet_revision,
  };
}

async function rpcWithTransport<T>(
  failureCode: string,
  maybePromise: PromiseLike<PostgrestRpcResponse<T>>,
): Promise<T> {
  try {
    const [response, transportErr] = await handleAsync(maybePromise);
    if (transportErr) {
      throw new Error(
        `${failureCode}:${safeString(transportErr.message, 120)}`,
      );
    }
    if (response.error) {
      throw new Error(
        `${failureCode}:${safeString(response.error.message, 120)}`,
      );
    }
    return response.data;
  } catch (error) {
    throw error instanceof Error
      ? error
      : new Error(`${failureCode}:ASYNC_TRANSPORT_FAILED`);
  }
}

export type KnowledgeSnapshot = {
  id: string;
  schema_version: string;
  content_checksum: string;
  knowledge: Record<string, unknown>;
};

// About 15,000 tokens: room for roughly 500 products in the compact form below.
const MAX_KNOWLEDGE_CONTEXT_CHARS = 60000;

const asRecord = (value: unknown): Record<string, unknown> =>
  value && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : {};

/** One catalogue value on one line: it can never add a field or a line of its own. */
const cell = (value: unknown): string =>
  typeof value === "string" ? value.replace(/[\r\n|;]+/g, " ").trim() : "";

/** Groups every term Core mapped to a SKU, leaving out the SKU and name already on its line. */
function otherNamesBySku(
  terminology: Record<string, unknown>,
): Map<string, string[]> {
  const bySku = new Map<string, string[]>();
  for (const [term, sku] of Object.entries(terminology)) {
    if (typeof sku !== "string") continue;
    bySku.set(sku, [...(bySku.get(sku) ?? []), term]);
  }
  return bySku;
}

function productLines(knowledge: Record<string, unknown>): string[] {
  const terms = otherNamesBySku(asRecord(knowledge.terminology));
  return Object.entries(asRecord(knowledge.sku_map)).map(([sku, raw]) => {
    const product = asRecord(raw);
    const name = cell(product.name);
    const seen = new Set([sku.toLowerCase(), name.toLowerCase()]);
    const otherNames = [product.short_name_ref, ...(terms.get(sku) ?? [])]
      .map(cell)
      .filter((value) => {
        const key = value.toLowerCase();
        if (!key || seen.has(key)) return false;
        seen.add(key);
        return true;
      });
    return [
      cell(sku),
      name,
      cell(product.family),
      cell(product.packaging_code),
      otherNames.join("; "),
    ].join("|");
  });
}

/**
 * The model needs the products, their other names, packaging and the ambiguous terms. Provenance ids and the
 * repeated lookup tables stay in Core; sending them made any catalogue beyond a few products exceed the ceiling.
 */
function compactKnowledge(knowledge: Record<string, unknown>): string {
  if (Object.keys(asRecord(knowledge.sku_map)).length === 0) {
    const { source_catalogue_version_ids: _provenance, ...rest } = knowledge;
    return `knowledge=${JSON.stringify(rest)}`;
  }
  const packaging = Object.entries(asRecord(knowledge.packaging)).map((
    [code, raw],
  ) => `${cell(code)}|${cell(asRecord(raw).unit)}`);
  const ambiguous = Array.isArray(knowledge.ambiguous_terms)
    ? knowledge.ambiguous_terms.map(cell).filter(Boolean)
    : [];
  return [
    "products (sku|name|family|packaging|other names):",
    ...productLines(knowledge),
    "packaging (code|unit):",
    ...packaging,
    "ambiguous terms (ask which product is meant, never guess):",
    ambiguous.join("; "),
  ].join("\n");
}

export function formatKnowledgeSnapshotContext(
  snapshot: KnowledgeSnapshot,
): string {
  const knowledge = compactKnowledge(snapshot.knowledge);
  if (knowledge.length > MAX_KNOWLEDGE_CONTEXT_CHARS) {
    throw new Error("KNOWLEDGE_SNAPSHOT_CONTEXT_TOO_LARGE");
  }
  return [
    "Governed intelligence knowledge snapshot",
    `schema_version=${snapshot.schema_version}`,
    `content_checksum=${snapshot.content_checksum}`,
    knowledge,
  ].join("\n");
}

function evidenceLabel(message: LoadedMessage, extra = ""): string {
  return `[evidence provider_message_id=${message.providerMessageId} type=${message.messageType}${
    message.timestamp ? ` time=${message.timestamp}` : ""
  }${extra}]`;
}

/** Rejects a packet whose message count exceeds the supported ceiling (deterministic, never retried usefully). */
export function assertPacketMessageCount(count: number): void {
  if (count > MAX_PACKET_MESSAGES) {
    throw new Error("INTERPRETATION_PACKET_TOO_LARGE");
  }
}

/**
 * For packets above the legacy size, every media item must have been retrieved and attached to the model
 * request. Otherwise the interpretation would claim coverage of evidence it never saw.
 */
export function assertOversizedMediaComplete(
  messages: LoadedMessage[],
  processedMediaIds: string[],
  failureCodes: string[] = [],
): void {
  if (messages.length <= LEGACY_PACKET_MESSAGES) return;
  // Count occurrences, not just ids: two messages may share a provider id (uniqueness is per provider),
  // and one successful fetch must not vouch for a failed sibling.
  const processedCounts = new Map<string, number>();
  for (const providerMessageId of processedMediaIds) {
    processedCounts.set(
      providerMessageId,
      (processedCounts.get(providerMessageId) ?? 0) + 1,
    );
  }
  const media = messages.filter((message) =>
    MEDIA_TYPES.has(message.messageType)
  );
  const missing = media.filter((message) => {
    const remaining = processedCounts.get(message.providerMessageId) ?? 0;
    if (remaining === 0) return true;
    processedCounts.set(message.providerMessageId, remaining - 1);
    return false;
  });
  if (missing.length > 0) {
    const reasons = [...new Set(failureCodes)].slice(0, 3).join(",");
    throw new Error(
      `OVERSIZED_PACKET_MEDIA_INCOMPLETE:missing=${missing.length}/${media.length}${
        reasons ? ` reasons=${reasons}` : ""
      }`,
    );
  }
}

/**
 * Rows without a provider message id are dropped after loading, which would silently remove evidence from
 * a large packet before the completeness check can see it. Reject them while the raw rows are still counted.
 */
export function assertProviderIdsPresent(
  rows: Array<{ provider_message_id?: string | null }>,
): void {
  if (rows.length <= LEGACY_PACKET_MESSAGES) return;
  if (rows.some((row) => !safeString(row.provider_message_id, 240))) {
    throw new Error("PACKET_MESSAGE_ID_MISSING");
  }
}

export type PrepareContentDeps = {
  download: typeof downloadGovernedWhatsAppMedia;
  now: () => number;
};

export async function prepareContent(
  messages: LoadedMessage[],
  knowledgeSnapshot: KnowledgeSnapshot,
  deps: PrepareContentDeps = {
    download: downloadGovernedWhatsAppMedia,
    now: Date.now,
  },
): Promise<{
  parts: GeminiPart[];
  warnings: string[];
  processedMediaIds: string[];
}> {
  const knowledgeContext = formatKnowledgeSnapshotContext(knowledgeSnapshot);
  const parts: GeminiPart[] = [
    textPart(`${systemPrompt}\n\n${knowledgeContext}`),
  ];
  const warnings: string[] = [];
  const processedMediaIds: string[] = [];
  const failureCodes: string[] = [];
  let packetBytes = 0;
  const mediaPhaseStartedAt = deps.now();

  for (const message of messages) {
    if (!MEDIA_TYPES.has(message.messageType)) {
      parts.push(
        textPart(
          `${evidenceLabel(message)}\n${message.content || "[empty text]"}`,
        ),
      );
      continue;
    }

    if (!message.mediaUrl) {
      failureCodes.push("MEDIA_URL_MISSING");
      warnings.push(
        `${message.providerMessageId}: ${message.messageType} has no retrievable media URL`,
      );
      parts.push(
        textPart(
          `${evidenceLabel(message, " media_unavailable=true")}\n${
            message.content || "[media unavailable]"
          }`,
        ),
      );
      continue;
    }

    try {
      const remainingMs = MEDIA_PHASE_BUDGET_MS -
        (deps.now() - mediaPhaseStartedAt);
      if (remainingMs <= 0) throw new Error("MEDIA_PHASE_BUDGET_EXCEEDED");
      const media = await deps.download(
        message.mediaUrl,
        maxBytes(message.messageType),
        remainingMs,
      );
      validateMime(message.messageType, media.mime);
      packetBytes += media.bytes.byteLength;
      if (packetBytes > MAX_PACKET_MEDIA_BYTES) {
        throw new Error("PACKET_MEDIA_TOO_LARGE");
      }

      parts.push(
        textPart(
          `${evidenceLabel(message)}${
            message.content ? `\nCAPTION: ${message.content}` : ""
          }`,
        ),
      );
      parts.push(inlineMediaPart(media.bytes, media.mime));
      processedMediaIds.push(message.providerMessageId);
    } catch (error) {
      const code = error instanceof Error
        ? error.message
        : "MEDIA_PROCESSING_FAILED";
      // An aggregate overflow in a larger packet is permanent for the same evidence: surface it as the
      // deterministic PACKET_MEDIA_TOO_LARGE (governed human review) instead of retrying a partial packet.
      if (
        code === "PACKET_MEDIA_TOO_LARGE" &&
        messages.length > LEGACY_PACKET_MESSAGES
      ) {
        throw error;
      }
      failureCodes.push(code);
      warnings.push(`${message.providerMessageId}: ${code}`);
      parts.push(
        textPart(
          `${evidenceLabel(message, " media_processing_failed=true")}\n${
            message.content || "[media could not be interpreted]"
          }`,
        ),
      );
    }
  }

  // Never persist an interpretation that silently omits media from a larger packet.
  // Existing small-packet warning behaviour is preserved for compatibility.
  assertOversizedMediaComplete(messages, processedMediaIds, failureCodes);
  return { parts, warnings, processedMediaIds };
}

async function sha256(value: string): Promise<string> {
  const digest = await crypto.subtle.digest(
    "SHA-256",
    new TextEncoder().encode(value),
  );
  return [...new Uint8Array(digest)].map((byte) =>
    byte.toString(16).padStart(2, "0")
  ).join("");
}

async function loadPacket(
  admin: SupabaseClient,
  packetId: string,
): Promise<LoadedMessage[]> {
  const [packetResponse, packetTransportErr] = await handleAsync(
    admin
      .from("whatsapp_message_packets")
      .select("id")
      .eq("id", packetId)
      .maybeSingle(),
  );
  if (packetTransportErr) {
    throw new Error(
      `PACKET_LOOKUP_FAILED:${safeString(packetTransportErr.message, 120)}`,
    );
  }
  const { data: packet, error: packetError } = packetResponse;
  if (packetError || !packet) throw new Error("PACKET_NOT_FOUND");

  const [messageResponse, messageTransportErr] = await handleAsync(
    admin
      .from("whatsapp_messages")
      .select(
        "provider_message_id, content, message_type, media_url, message_timestamp, packet_sequence",
      )
      .eq("packet_id", packetId)
      .eq("direction", "inbound")
      .order("packet_sequence", { ascending: true })
      .limit(MAX_PACKET_MESSAGES + 1),
  );
  if (messageTransportErr) {
    throw new Error(
      `PACKET_MESSAGE_LOOKUP_FAILED:${
        safeString(messageTransportErr.message, 120)
      }`,
    );
  }
  const { data, error } = messageResponse;
  if (error) throw new Error("PACKET_MESSAGE_LOOKUP_FAILED");
  const rows = (data ?? []) as PacketMessage[];
  if (!rows.length) throw new Error("PACKET_EMPTY");
  assertPacketMessageCount(rows.length);
  assertProviderIdsPresent(rows);
  return rows.map((row) => ({
    providerMessageId: safeString(row.provider_message_id, 240),
    content: safeString(row.content, 6000),
    messageType: safeString(row.message_type, 40).toLowerCase() || "text",
    mediaUrl: safeString(row.media_url, 5000),
    timestamp: safeString(row.message_timestamp, 80),
  })).filter((row) => Boolean(row.providerMessageId));
}

async function loadCaseContext(
  admin: SupabaseClient,
  caseId: string,
): Promise<LoadedMessage[]> {
  const [rpcResponse, rpcTransportErr] = await handleAsync(
    admin.rpc("whatsapp_case_context_messages", {
      p_case_id: caseId,
    }),
  );
  if (rpcTransportErr) {
    throw new Error(
      `CASE_CONTEXT_MESSAGE_LOOKUP_FAILED:${
        safeString(rpcTransportErr.message, 120)
      }`,
    );
  }
  const { data, error } = rpcResponse;
  if (error) throw new Error("CASE_CONTEXT_MESSAGE_LOOKUP_FAILED");
  const rows = (data ?? []) as PacketMessage[];
  if (!rows.length) throw new Error("CASE_CONTEXT_EMPTY");
  assertPacketMessageCount(rows.length);
  assertProviderIdsPresent(rows);
  return rows.map((row) => ({
    providerMessageId: safeString(row.provider_message_id, 240),
    content: safeString(row.content, 6000),
    messageType: safeString(row.message_type, 40).toLowerCase() || "text",
    mediaUrl: safeString(row.media_url, 5000),
    timestamp: safeString(row.message_timestamp, 80),
  })).filter((row) => Boolean(row.providerMessageId));
}

function parseActiveKnowledgeSnapshotResult(
  data: Record<string, unknown> | null,
  error: { message: string } | null,
): KnowledgeSnapshot {
  if (error) {
    throw new Error(
      `KNOWLEDGE_SNAPSHOT_LOAD_FAILED:${safeString(error.message, 120)}`,
    );
  }
  if (!data || typeof data !== "object") {
    throw new Error("KNOWLEDGE_SNAPSHOT_NOT_ACTIVELY_GOVERNED");
  }
  const id = safeString(data.id, 80);
  const schemaVersion = safeString(data.schema_version, 120);
  const contentChecksum = safeString(data.content_checksum, 80);
  const knowledge = data.knowledge;
  if (
    !id || !schemaVersion || contentChecksum.length !== 64 ||
    !knowledge || typeof knowledge !== "object" || Array.isArray(knowledge)
  ) {
    throw new Error("KNOWLEDGE_SNAPSHOT_MALFORMED");
  }
  return {
    id,
    schema_version: schemaVersion,
    content_checksum: contentChecksum,
    knowledge: knowledge as Record<string, unknown>,
  };
}

async function loadActiveKnowledgeSnapshot(
  admin: SupabaseClient,
): Promise<KnowledgeSnapshot> {
  const [snapshotResponse, snapshotTransportErr] = await handleAsync(
    admin.rpc("whatsapp_active_intelligence_knowledge_snapshot"),
  );
  if (snapshotTransportErr) {
    throw new Error(
      `KNOWLEDGE_SNAPSHOT_LOAD_FAILED:${
        safeString(snapshotTransportErr.message, 120)
      }`,
    );
  }
  return parseActiveKnowledgeSnapshotResult(
    snapshotResponse.data as Record<string, unknown> | null,
    snapshotResponse.error,
  );
}

// skipcq: JS-R1005
export const sanitizeInterpretation = (
  raw: unknown,
  messages: LoadedMessage[],
  infrastructureWarnings: string[],
): Record<string, unknown> => {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    throw new Error("INTERPRETER_INVALID_SCHEMA");
  }
  const obj = raw as Record<string, unknown>;
  if (
    !obj.conclusion || typeof obj.conclusion !== "object" ||
    Array.isArray(obj.conclusion)
  ) {
    throw new Error("INTERPRETER_INVALID_SCHEMA");
  }

  const conclusionRaw = obj.conclusion as Record<string, unknown>;
  const intent = safeString(conclusionRaw.intent, 32).toUpperCase();
  if (!ALLOWED_INTENTS.has(intent)) {
    throw new Error("INTERPRETER_INVALID_SCHEMA");
  }

  const allowedIds = new Set(
    messages.map((message) => message.providerMessageId),
  );
  const base = sanitizeInterpretResult(
    raw,
    "packet",
    infrastructureWarnings,
    allowedIds,
  );
  if (!base.conclusion.summary || !base.conclusion.recommended_action) {
    throw new Error("INTERPRETER_INVALID_SCHEMA");
  }

  const primaryDepartmentRaw = safeString(conclusionRaw.primary_department, 32)
    .toUpperCase();
  const primaryDepartment = ALLOWED_DEPARTMENTS.has(primaryDepartmentRaw)
    ? primaryDepartmentRaw
    : "";

  const contributorDepartments = safeStringArray(
    conclusionRaw.contributor_departments,
    8,
    32,
  )
    .map((value) => value.toUpperCase())
    .filter((value) => ALLOWED_DEPARTMENTS.has(value));

  const replyClearanceRaw = safeString(conclusionRaw.reply_clearance, 40)
    .toUpperCase();
  const replyClearance = ALLOWED_REPLY_CLEARANCE.has(replyClearanceRaw)
    ? replyClearanceRaw
    : DEFAULT_REPLY_CLEARANCE;

  return {
    ...base,
    conclusion: {
      ...base.conclusion,
      intent,
      primary_department: primaryDepartment,
      contributor_departments: contributorDepartments,
      reply_clearance: replyClearance,
      draft_reply: safeString(conclusionRaw.draft_reply, 4000),
      human_review_required: true,
      automatic_action_authority: "HUMAN_OR_DEPARTMENT_REVIEW_REQUIRED",
    },
  };
};

const str = { type: "STRING" } as const;
const strArray = { type: "ARRAY", items: str } as const;

/**
 * Structured-output contract for the packet interpretation. It mirrors the
 * "Return JSON only" shape in the system prompt; the sanitizer remains the
 * authority and still validates every field fail-closed.
 */
export const PACKET_RESPONSE_SCHEMA: Record<string, unknown> = {
  type: "OBJECT",
  properties: {
    normalized_text: str,
    extracted_text: str,
    language: str,
    confidence: { type: "NUMBER" },
    warnings: strArray,
    source_kind: str,
    conclusion: {
      type: "OBJECT",
      properties: {
        intent: str,
        summary: str,
        explicit_facts: {
          type: "ARRAY",
          items: {
            type: "OBJECT",
            properties: {
              provider_message_id: str,
              kind: str,
              value: str,
            },
            required: ["provider_message_id", "kind", "value"],
          },
        },
        order_lines: {
          type: "ARRAY",
          items: {
            type: "OBJECT",
            properties: {
              product_name: str,
              sku: str,
              quantity: { type: "NUMBER", nullable: true },
              unit: str,
              status: str,
              evidence_ids: strArray,
            },
            required: ["product_name", "status", "evidence_ids"],
          },
        },
        corrections: {
          type: "ARRAY",
          items: {
            type: "OBJECT",
            properties: {
              provider_message_id: str,
              supersedes: str,
              replacement: str,
            },
            required: ["provider_message_id", "replacement"],
          },
        },
        ambiguities: strArray,
        primary_department: str,
        contributor_departments: strArray,
        reply_clearance: str,
        draft_reply: str,
        recommended_action: str,
        human_review_required: { type: "BOOLEAN" },
        automatic_action_authority: str,
      },
      required: ["intent", "summary", "recommended_action"],
    },
  },
  required: ["conclusion"],
};

/** Low-variance decoding: the task is extraction, not generation. */
const PACKET_TEMPERATURE = 0.1;

const DISPATCH_LEASE_MS = 120_000;
const LEASE_SAFETY_MARGIN_MS = 5_000;
/** The longest a provider call can run, reserved for the re-ask. */
const REASK_PROVIDER_BUDGET_MS = GEMINI_TIMEOUT_MS;
/** Compact-output hint appended to the re-ask so it can differ from a truncated first reply. */
const REASK_HINT =
  "Your previous reply was not a complete, valid JSON object for the required schema. Reply again with ONLY the complete JSON object, as compact as possible: short summary, no commentary.";

/** Failures that a single immediate re-ask can plausibly cure (malformed output). */
const RECOVERABLE_OUTPUT_ERRORS = new Set([
  "INTERPRETER_INVALID_JSON",
  "INTERPRETER_INVALID_SCHEMA",
]);

export type AiAttemptDeps = {
  generate: (request: GeminiRequest) => Promise<string>;
  now: () => number;
  /** When the dispatch lease was claimed (request entry); bounds the re-ask. */
  leaseStartedAt: number;
};

/**
 * Bounded recovery: one immediate re-ask when the model returned unusable
 * JSON/schema, only while the lease deadline allows. Anything else, and any
 * second failure, propagates unchanged to the governed retry/dead-letter path.
 */
export async function interpretWithRecovery(
  parts: GeminiPart[],
  messages: LoadedMessage[],
  warnings: string[],
  deps: AiAttemptDeps,
): Promise<Record<string, unknown>> {
  const options = {
    responseSchema: PACKET_RESPONSE_SCHEMA,
    temperature: PACKET_TEMPERATURE,
  };
  for (let attempt = 0;; attempt += 1) {
    try {
      const request = buildGeminiRequest(
        attempt === 0 ? parts : [...parts, textPart(REASK_HINT)],
        options,
      );
      const raw = await deps.generate(request);
      let parsed: unknown;
      try {
        parsed = JSON.parse(raw);
      } catch {
        throw new Error("INTERPRETER_INVALID_JSON");
      }
      return sanitizeInterpretation(parsed, messages, warnings);
    } catch (error) {
      const code = error instanceof Error ? error.message : "";
      // The re-ask may run a full provider call; only start it if that still fits
      // inside the lease measured from the claim, media preparation included.
      const leaseRoom = DISPATCH_LEASE_MS - LEASE_SAFETY_MARGIN_MS -
        REASK_PROVIDER_BUDGET_MS - (deps.now() - deps.leaseStartedAt);
      const canRetry = attempt === 0 && RECOVERABLE_OUTPUT_ERRORS.has(code) &&
        leaseRoom > 0;
      if (!canRetry) throw error;
    }
  }
}

async function callAi(
  apiKey: string,
  messages: LoadedMessage[],
  knowledgeSnapshot: KnowledgeSnapshot,
  leaseStartedAt: number,
) {
  const prepared = await prepareContent(messages, knowledgeSnapshot);
  const interpretation = await interpretWithRecovery(
    prepared.parts,
    messages,
    prepared.warnings,
    {
      generate: (request) => callGeminiGenerateContent(apiKey, request),
      now: Date.now,
      leaseStartedAt,
    },
  );
  return { interpretation, processedMediaIds: prepared.processedMediaIds };
}

async function completeOneMedia(
  admin: SupabaseClient,
  providerId: string,
  fingerprint: string,
): Promise<void> {
  try {
    await rpcWithTransport(
      `MEDIA_COMPLETION_FAILED:${providerId}`,
      admin.rpc("complete_whatsapp_media_processing", {
        p_provider_message_id: providerId,
        p_state: "SUCCEEDED",
        p_attempt_key: `packet-ai:${fingerprint}`,
        p_detail: {
          worker: "whatsapp-packet-ai-worker",
          provider: PROVIDER,
          model: MODEL,
        },
      }),
    );
  } catch (error) {
    throw error instanceof Error ? error : new Error(
      `MEDIA_COMPLETION_FAILED:${providerId}:ASYNC_TRANSPORT_FAILED`,
    );
  }
}

export async function completeMediaSequentially(
  admin: SupabaseClient,
  ids: string[],
  fingerprint: string,
): Promise<void> {
  try {
    const uniqueIds = [...new Set(ids)];
    for (const providerId of uniqueIds) {
      await completeOneMedia(admin, providerId, fingerprint);
    }
  } catch (error) {
    throw error instanceof Error
      ? error
      : new Error("MEDIA_COMPLETION_FAILED:ASYNC_TRANSPORT_FAILED");
  }
}

async function materializeCase(
  admin: SupabaseClient,
  packetId: string,
  interpretationId: string,
  lease?: DispatchLease | null,
): Promise<Record<string, unknown>> {
  const data = await rpcWithTransport(
    "CASE_MATERIALIZATION_FAILED",
    admin.rpc(
      "whatsapp_materialize_packet_ai_case",
      withDispatchLeaseRpcArgs({
        p_packet_id: packetId,
        p_interpretation_id: interpretationId,
      }, lease),
    ),
  );
  return data && typeof data === "object"
    ? data as Record<string, unknown>
    : {};
}

const NON_ORDER_GOVERNANCE_CASE_TYPES = new Set([
  "ENQUIRY",
  "COMPLAINT",
  "PAYMENT_ADVICE",
  "ACCOUNT_QUERY",
  "DISPATCH",
  "SPECIFICATION",
  "UNCLASSIFIED",
]);

/**
 * Apply deterministic Core-C governance after packet AI has materialized a
 * non-order communication case. AI routing/reply fields remain advisory; the
 * Core RPC decides accountable team, SLA and whether a safe receipt is queued.
 */
export async function applyNonOrderGovernance(
  admin: SupabaseClient,
  caseResult: Record<string, unknown>,
  interpretationId: string,
  interpretation: unknown,
): Promise<Record<string, unknown> | null> {
  const caseId = safeString(caseResult.case_id, 80);
  const caseType = safeString(caseResult.case_type, 40).toUpperCase();
  if (!caseId || !NON_ORDER_GOVERNANCE_CASE_TYPES.has(caseType)) return null;

  const interpretationRecord =
    interpretation && typeof interpretation === "object" &&
      !Array.isArray(interpretation)
      ? interpretation as Record<string, unknown>
      : {};
  const rawConclusion = interpretationRecord.conclusion;
  const conclusion = rawConclusion && typeof rawConclusion === "object" &&
      !Array.isArray(rawConclusion)
    ? rawConclusion as Record<string, unknown>
    : {};

  const data = await rpcWithTransport(
    "NON_ORDER_GOVERNANCE_FAILED",
    admin.rpc("whatsapp_apply_non_order_case_governance_v1", {
      p_case_id: caseId,
      p_interpretation_id: interpretationId,
      p_intent: safeString(conclusion.intent, 40).toUpperCase() || "UNCLEAR",
      p_primary_department:
        safeString(conclusion.primary_department, 40).toUpperCase() || null,
      p_reply_clearance:
        safeString(conclusion.reply_clearance, 60).toUpperCase() || null,
      p_draft_reply: safeString(conclusion.draft_reply, 2000) || null,
    }),
  );

  return data && typeof data === "object"
    ? data as Record<string, unknown>
    : {};
}

async function persistInterpretationGoverned(
  admin: SupabaseClient,
  packetId: string,
  fingerprint: string,
  providerIds: string[],
  interpretation: Record<string, unknown>,
  knowledgeSnapshot: KnowledgeSnapshot,
  lease?: DispatchLease | null,
): Promise<string> {
  const data = await rpcWithTransport(
    "INTERPRETATION_PERSIST_FAILED",
    admin.rpc(
      "whatsapp_persist_packet_ai_interpretation_governed",
      withDispatchLeaseRpcArgs({
        p_packet_id: packetId,
        p_content_fingerprint: fingerprint,
        p_provider_message_ids: providerIds,
        p_interpretation: interpretation,
        p_model_version: `${PROVIDER}/${MODEL}`,
        p_knowledge_snapshot_id: knowledgeSnapshot.id,
        p_knowledge_snapshot_schema_version: knowledgeSnapshot.schema_version,
        p_knowledge_snapshot_content_checksum:
          knowledgeSnapshot.content_checksum,
        p_interpretation_schema_version: INTERPRETATION_SCHEMA_VERSION,
        p_prompt_policy_version: PROMPT_POLICY_VERSION,
        p_resolver_policy_version: RESOLVER_POLICY_VERSION,
      }, lease),
    ),
  );
  const id = safeString(data, 80);
  if (!id) throw new Error("INTERPRETATION_ID_MISSING");
  return id;
}

/** True only when the claim RPC returned a composite row with every column NULL. */
function isEmptyClaimRow(row: Record<string, unknown>): boolean {
  const values = Object.values(row);
  return values.length > 0 &&
    values.every((value) => value === null || value === undefined);
}

function parseDispatchLeaseRow(data: unknown): DispatchLease | null {
  if (!data) return null;
  const row = data as Record<string, unknown>;
  // An idle queue returns a composite row whose every column is NULL (truthy
  // in JSON). That is NO_JOB, not a malformed claim. Any partially populated
  // row still fails closed below.
  if (isEmptyClaimRow(row)) return null;
  const id = safeString(row.id, 80);
  const packetId = safeString(row.packet_id, 80);
  const token = safeString(row.lease_token, 80);
  const revision = Number(row.packet_revision);
  const executionKind = safeString(row.execution_kind, 32);
  const caseId = safeString(row.case_id, 80) || null;
  const contextRevisionRaw = row.context_revision;
  const contextRevision =
    contextRevisionRaw === null || contextRevisionRaw === undefined
      ? null
      : Number(contextRevisionRaw);
  const caseContextValid = executionKind !== "CASE_CONTEXT" || (
    caseId && contextRevision !== null &&
    Number.isSafeInteger(contextRevision) && contextRevision >= 1
  );
  if (
    !id || !packetId || !token || !Number.isSafeInteger(revision) ||
    revision < 1 ||
    (executionKind !== "PACKET" && executionKind !== "CASE_CONTEXT") ||
    !caseContextValid
  ) {
    throw new Error("DISPATCH_CLAIM_INVALID");
  }
  return {
    id,
    packet_id: packetId,
    packet_revision: revision,
    lease_token: token,
    execution_kind: executionKind as "PACKET" | "CASE_CONTEXT",
    case_id: caseId,
    context_revision: contextRevision,
  };
}

async function claimDispatchLease(
  admin: SupabaseClient,
): Promise<DispatchLease | null> {
  const data = await rpcWithTransport(
    "DISPATCH_CLAIM_FAILED",
    admin.rpc("claim_whatsapp_packet_ai_dispatch_job", {
      p_lease_seconds: 120,
    }),
  );
  return parseDispatchLeaseRow(data);
}

/** Claims the governed dispatch lease for one explicit packet id (direct-path callers). */
async function claimDispatchLeaseForPacket(
  admin: SupabaseClient,
  packetId: string,
): Promise<DispatchLease | null> {
  const data = await rpcWithTransport(
    "DISPATCH_CLAIM_FAILED",
    admin.rpc("claim_whatsapp_packet_ai_dispatch_job_for_packet", {
      p_packet_id: packetId,
      p_lease_seconds: 120,
    }),
  );
  return parseDispatchLeaseRow(data);
}

/**
 * MC#629 activation repair: a CASE_CONTEXT job raised by
 * whatsapp_continue_case_after_identity_confirmation() carries no new
 * WhatsApp message -- the "new fact" is an operator-confirmed identity, not
 * text evidence to re-interpret. That trigger already clones the real,
 * original AI interpretation verbatim into a new row (see the MC#629
 * migration) specifically so this worker can skip the Gemini call entirely
 * and re-run governed materialization/autonomy directly against it. Returns
 * null for every other job (clarification-answer CASE_CONTEXT jobs and all
 * PACKET jobs), which take the existing AI path unchanged.
 */
async function identityConfirmationContinuationInterpretationId(
  admin: SupabaseClient,
  lease: DispatchLease,
): Promise<string | null> {
  if (lease.execution_kind !== "CASE_CONTEXT" || !lease.case_id) return null;
  const { data, error } = await admin
    .from("whatsapp_case_identity_confirmation_continuations")
    .select("cloned_interpretation_id")
    .eq("case_id", lease.case_id)
    .eq("context_revision", lease.context_revision)
    .maybeSingle();
  if (error) {
    throw new Error(
      `IDENTITY_CONTINUATION_LOOKUP_FAILED:${safeString(error.message, 120)}`,
    );
  }
  return data?.cloned_interpretation_id
    ? safeString(data.cloned_interpretation_id, 80)
    : null;
}

/** Reads the current dispatch-job state for one packet without mutating queue authority. */
async function dispatchJobState(
  admin: SupabaseClient,
  packetId: string,
): Promise<string | null> {
  const { data, error } = await admin
    .from("whatsapp_packet_ai_dispatch_jobs")
    .select("state")
    .eq("packet_id", packetId)
    .maybeSingle();
  if (error) {
    throw new Error(
      `DISPATCH_STATE_LOOKUP_FAILED:${safeString(error.message, 120)}`,
    );
  }
  return data?.state ? String(data.state) : null;
}

/** Completes orphan outbox rows once interpretation evidence already exists for the packet. */
async function _reconcileDirectPathDispatchOutcome(
  admin: SupabaseClient,
  packetId: string,
): Promise<void> {
  try {
    await rpcWithTransport(
      "DISPATCH_DIRECT_PATH_RECONCILE_FAILED",
      admin.rpc("reconcile_whatsapp_packet_ai_dispatch_after_outcome", {
        p_packet_id: packetId,
      }),
    );
  } catch (error) {
    console.warn(
      "[whatsapp-packet-ai-worker] direct-path dispatch reconcile failed",
      error instanceof Error
        ? error.message.slice(0, 160)
        : "DISPATCH_RECONCILE_FAILED",
    );
  }
}

async function completeDispatchLease(
  admin: SupabaseClient,
  lease: DispatchLease,
): Promise<void> {
  try {
    const data = await rpcWithTransport(
      "DISPATCH_COMPLETE_FAILED",
      admin.rpc("complete_whatsapp_packet_ai_dispatch_job", {
        p_job_id: lease.id,
        p_lease_token: lease.lease_token,
        p_packet_revision: lease.packet_revision,
      }),
    );
    if (data !== true) throw new Error("DISPATCH_COMPLETE_FAILED");
  } catch (error) {
    throw error instanceof Error
      ? error
      : new Error("DISPATCH_COMPLETE_FAILED");
  }
}

async function retryDispatchLease(
  admin: SupabaseClient,
  lease: DispatchLease,
  error: unknown,
): Promise<void> {
  const code = error instanceof Error
    ? error.message.split(":")[0]
    : "PACKET_AI_FAILED";
  if (code === "DISPATCH_LEASE_SUPERSEDED") return;
  const knowledge = code.startsWith("KNOWLEDGE_SNAPSHOT_");
  try {
    await rpcWithTransport(
      "DISPATCH_RETRY_FAILED",
      admin.rpc("retry_whatsapp_packet_ai_dispatch_job", {
        p_job_id: lease.id,
        p_lease_token: lease.lease_token,
        p_packet_revision: lease.packet_revision,
        p_error_code: code,
        p_error_detail: error instanceof Error
          ? error.message.slice(0, 500)
          : "",
        p_knowledge_authority_failure: knowledge,
      }),
    );
  } catch (retryDispatchError) {
    const message = retryDispatchError instanceof Error
      ? retryDispatchError.message
      : "DISPATCH_RETRY_FAILED";
    throw new Error(message);
  }
}

export const trustedServiceRoleAuthorization = (
  authorization: string,
  configuredServiceSecret = "",
): boolean =>
  sharedTrustedServiceRoleAuthorization(authorization, configuredServiceSecret);
async function handleRequest(req: Request): Promise<Response> {
  if (req.method !== "POST") {
    return respond({ success: false, error: "METHOD_NOT_ALLOWED" }, 405);
  }
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  const authorization = req.headers.get("Authorization") ?? "";
  if (
    !serviceRoleKey ||
    (!trustedServiceRoleAuthorization(authorization) &&
      !trustedServiceRoleAuthorization(authorization, serviceRoleKey))
  ) {
    return respond(
      { success: false, error: "TRUSTED_PROCESSOR_REQUIRED" },
      401,
    );
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  if (!supabaseUrl) {
    return respond({ success: false, error: "WORKER_NOT_CONFIGURED" }, 503);
  }
  const admin = createClient(supabaseUrl, serviceRoleKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  const body = await req.json().catch(() => ({})) as Record<string, unknown>;
  try {
    return respond(await processWorkerRequest(admin, body));
  } catch (error) {
    if (error instanceof WorkerRequestError) {
      return respond(error.body, error.status);
    }
    throw error;
  }
}

/**
 * Trusted in-process worker execution for same-runtime preview certification only.
 * Callers must already hold a service-role Supabase client for the pinned preview project.
 */
export async function processWorkerRequest(
  admin: SupabaseClient,
  body: Record<string, unknown>,
): Promise<Record<string, unknown>> {
  const requestStartedAt = Date.now();
  const claimNext = body.claim_next === true;
  const requestedPacketId = safeString(body.packet_id, 80);
  let lease: DispatchLease | null = null;
  if (claimNext) {
    try {
      lease = await claimDispatchLease(admin);
    } catch (claimError) {
      throw claimError instanceof Error
        ? claimError
        : new Error("DISPATCH_CLAIM_FAILED");
    }
    if (!lease) return { success: true, idle: true };
  } else if (
    /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i
      .test(requestedPacketId)
  ) {
    try {
      lease = await claimDispatchLeaseForPacket(admin, requestedPacketId);
    } catch (claimError) {
      throw claimError instanceof Error
        ? claimError
        : new Error("DISPATCH_CLAIM_FAILED");
    }
    if (!lease) {
      const state = await dispatchJobState(admin, requestedPacketId);
      if (state === "LEASED") {
        return {
          success: true,
          deferred: true,
          reason: "DISPATCH_LEASE_ACTIVE",
          packet_id: requestedPacketId,
        };
      }
      if (state === "COMPLETED") {
        return {
          success: true,
          deferred: true,
          reason: "DISPATCH_ALREADY_COMPLETED",
          packet_id: requestedPacketId,
        };
      }
      throw new WorkerRequestError(
        {
          success: false,
          deferred: true,
          reason: "DISPATCH_LEASE_REQUIRED",
          packet_id: requestedPacketId,
        },
        409,
      );
    }
  } else {
    throw new WorkerRequestError({
      success: false,
      error: "PACKET_ID_REQUIRED",
    }, 400);
  }

  const packetId = lease.packet_id;

  try {
    const continuationInterpretationId =
      await identityConfirmationContinuationInterpretationId(admin, lease);
    if (continuationInterpretationId) {
      const caseResult = await materializeCase(
        admin,
        packetId,
        continuationInterpretationId,
        lease,
      );
      await completeDispatchLease(admin, lease);
      return {
        success: true,
        identityConfirmationContinuation: true,
        packet_id: packetId,
        interpretation_id: continuationInterpretationId,
        communication_case: caseResult,
      };
    }

    const messages = lease?.execution_kind === "CASE_CONTEXT" && lease.case_id
      ? await loadCaseContext(admin, lease.case_id)
      : await loadPacket(admin, packetId);
    const knowledgeSnapshot = await loadActiveKnowledgeSnapshot(admin);
    const providerIds = messages.map((message) => message.providerMessageId);
    const fingerprint = await sha256(
      messages.map((message) =>
        [
          message.providerMessageId,
          message.messageType,
          message.content,
          message.timestamp,
        ].join("|")
      ).join("\n"),
    );

    const { data: existing, error: existingError } = await admin
      .from("whatsapp_packet_ai_interpretations")
      .select("id, interpretation")
      .eq("packet_id", packetId)
      .eq("content_fingerprint", fingerprint)
      .maybeSingle();
    if (existingError) {
      throw new Error(
        `INTERPRETATION_CACHE_LOOKUP_FAILED:${
          safeString(existingError.message, 120)
        }`,
      );
    }

    if (existing?.id) {
      const retried = await prepareContent(messages, knowledgeSnapshot);
      await completeMediaSequentially(
        admin,
        retried.processedMediaIds,
        fingerprint,
      );
      const caseResult = await materializeCase(
        admin,
        packetId,
        String(existing.id),
        lease,
      );
      await applyNonOrderGovernance(
        admin,
        caseResult,
        String(existing.id),
        existing.interpretation,
      );
      await completeDispatchLease(admin, lease);
      return {
        success: true,
        cached: true,
        packet_id: packetId,
        content_fingerprint: fingerprint,
        interpretation: existing.interpretation,
        communication_case: caseResult,
      };
    }

    // MC#629 fix: the key is only needed from this point on (a real AI call).
    // The identity-confirmation-continuation and cached-interpretation paths
    // above never reach here, so they must not depend on this key's presence.
    const apiKey = Deno.env.get("GEMINI_API_KEY");
    if (!apiKey) {
      throw new WorkerRequestError({
        success: false,
        error: "WORKER_NOT_CONFIGURED",
      }, 503);
    }

    const result = await callAi(
      apiKey,
      messages,
      knowledgeSnapshot,
      requestStartedAt,
    );
    await completeMediaSequentially(
      admin,
      result.processedMediaIds,
      fingerprint,
    );

    const interpretationId = await persistInterpretationGoverned(
      admin,
      packetId,
      fingerprint,
      providerIds,
      result.interpretation,
      knowledgeSnapshot,
      lease,
    );

    const caseResult = await materializeCase(
      admin,
      packetId,
      interpretationId,
      lease,
    );
    await applyNonOrderGovernance(
      admin,
      caseResult,
      interpretationId,
      result.interpretation,
    );
    await completeDispatchLease(admin, lease);
    return {
      success: true,
      packet_id: packetId,
      content_fingerprint: fingerprint,
      interpretation: result.interpretation,
      communication_case: caseResult,
    };
  } catch (error) {
    if (lease) {
      await retryDispatchLease(admin, lease, error).catch((retryError) => {
        console.error(
          "[whatsapp-packet-ai-worker]",
          retryError instanceof Error
            ? retryError.message.slice(0, 240)
            : "DISPATCH_RETRY_FAILED",
        );
      });
    }
    throw error;
  }
}

if (import.meta.main) {
  serve(async (req) => {
    try {
      return await handleRequest(req);
    } catch (error) {
      const code = error instanceof Error ? error.message : "PACKET_AI_FAILED";
      console.error("[whatsapp-packet-ai-worker]", code.slice(0, 240));
      return respond({ success: false, error: code.slice(0, 240) }, 502);
    }
  });
}

export { claimDispatchLease, parseDispatchLeaseRow };
