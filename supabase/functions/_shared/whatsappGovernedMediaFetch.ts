/** @file Governed HTTPS media retrieval for WhatsApp B2B interpretation workers. */

export const DEFAULT_WHATSAPP_MEDIA_HOST_SUFFIXES = [
  "click2api.in",
  "lookaside.fbsbx.com",
] as const;

export type GovernedMediaPayload = {
  bytes: Uint8Array;
  mime: string;
};

/** Returns the Supabase project API/storage host derived from injected SUPABASE_URL. */
const supabaseProjectMediaHostSuffixes = (): string[] => {
  const raw = Deno.env.get("SUPABASE_URL") ?? "";
  try {
    const host = new URL(raw).hostname.toLowerCase().replace(/\.$/, "");
    return host ? [host] : [];
  } catch {
    return [];
  }
};

/** Returns configured provider/CDN host suffixes from env plus defaults. */
export const configuredWhatsAppMediaHostSuffixes = (): string[] => {
  const configured = (Deno.env.get("WHATSAPP_MEDIA_ALLOWED_HOSTS") ?? "")
    .split(",")
    .map((host) => host.trim().toLowerCase().replace(/^\.+/, ""))
    .filter(Boolean);
  return [...new Set([
    ...DEFAULT_WHATSAPP_MEDIA_HOST_SUFFIXES,
    ...supabaseProjectMediaHostSuffixes(),
    ...configured,
  ])];
};

/** Parses and validates a WhatsApp provider media URL before any network fetch. skipcq: JS-R1005 */
export const parseGovernedWhatsAppMediaUrl = (mediaUrl: string): URL => {
  let parsed: URL;
  try {
    parsed = new URL(mediaUrl);
  } catch {
    throw new Error("MEDIA_URL_INVALID");
  }
  if (parsed.protocol !== "https:") {
    throw new Error("MEDIA_URL_PROTOCOL_NOT_ALLOWED");
  }
  if (parsed.username || parsed.password) {
    throw new Error("MEDIA_URL_CREDENTIALS_NOT_ALLOWED");
  }
  const hostname = parsed.hostname.toLowerCase().replace(/\.$/, "");
  const allowed = configuredWhatsAppMediaHostSuffixes().some(
    (suffix) => hostname === suffix || hostname.endsWith(`.${suffix}`),
  );
  if (!allowed) throw new Error("MEDIA_HOST_NOT_ALLOWED");
  return parsed;
};

/** Returns true when the host is the verified Click2API provider domain. */
export const isClick2ApiMediaHost = (hostname: string): boolean => {
  const host = hostname.toLowerCase();
  return host === "click2api.in" || host.endsWith(".click2api.in");
};

/** Reads a response body with a hard byte ceiling using bounded streaming. skipcq: JS-R1005 */
export const readBoundedResponseBody = async (
  response: Response,
  maxBytes: number,
): Promise<Uint8Array> => {
  if (!response.body) throw new Error("EMPTY_MEDIA");
  const reader = response.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  let doneReading = false;
  try {
    while (!doneReading) {
      const { done, value } = await reader.read();
      if (done) {
        doneReading = true;
        break;
      }
      if (value === undefined || value.byteLength === 0) continue;
      total += value.byteLength;
      if (total > maxBytes) {
        await reader.cancel("MEDIA_TOO_LARGE").catch(() => undefined);
        throw new Error("MEDIA_TOO_LARGE");
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  if (!total) throw new Error("EMPTY_MEDIA");
  const bytes = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return bytes;
};

/** Builds Click2API provider headers when the media host requires them. */
const click2ApiProviderHeaders = (): Record<string, string> => {
  const providerHeaders: Record<string, string> = {};
  const click2ApiKey = Deno.env.get("CLICK2API_API_KEY");
  const accessToken = Deno.env.get("CLICK2API_ACCESS_TOKEN");
  if (click2ApiKey) providerHeaders.apikey = click2ApiKey;
  if (accessToken) providerHeaders.Authorization = `Bearer ${accessToken}`;
  return providerHeaders;
};

/** Returns true for Meta-hosted media (WhatsApp Cloud CDN and Graph API). */
export const isMetaMediaHost = (hostname: string): boolean => {
  const host = hostname.toLowerCase().replace(/\.$/, "");
  return host === "lookaside.fbsbx.com" ||
    host.endsWith(".lookaside.fbsbx.com") ||
    host === "graph.facebook.com" ||
    host.endsWith(".graph.facebook.com");
};

/** Builds the Meta bearer header; the token is only ever sent to Meta hosts. */
const metaProviderHeaders = (): Record<string, string> => {
  const accessToken = (Deno.env.get("WHATSAPP_ACCESS_TOKEN") ?? "").trim();
  return accessToken ? { Authorization: `Bearer ${accessToken}` } : {};
};

/** Selects provider auth headers for an already-validated media host. */
export const providerHeadersForMediaHost = (
  hostname: string,
): Record<string, string> => {
  if (isClick2ApiMediaHost(hostname)) return click2ApiProviderHeaders();
  if (isMetaMediaHost(hostname)) return metaProviderHeaders();
  return {};
};

/**
 * Click2API's "Download Media From ID" base. The provider does not issue Meta
 * tokens, so Meta-hosted media has to be fetched by media id through them.
 */
const click2ApiMediaBase = (): string =>
  (Deno.env.get("CLICK2API_MEDIA_BASE_URL") ?? "https://crm.click2api.in/api/v1")
    .trim()
    .replace(/\/+$/, "");

const MEDIA_ID = /^\d{1,40}$/;

const click2ApiMediaUrlForId = (mediaId: string): string =>
  `${click2ApiMediaBase()}/${mediaId}`;

/** Rewrites a Meta media URL that carries a media id to the Click2API endpoint. */
export const resolveWhatsAppMediaRequestUrl = (url: URL): URL => {
  const mediaId = url.searchParams.get("mid") ?? "";
  if (
    !isMetaMediaHost(url.hostname) || !MEDIA_ID.test(mediaId) ||
    !Deno.env.get("CLICK2API_ACCESS_TOKEN")
  ) return url;
  return parseGovernedWhatsAppMediaUrl(click2ApiMediaUrlForId(mediaId));
};

/** True when a webhook media URL must be fetched through the governed downloader. */
export const needsGovernedMediaFetch = (mediaUrl: string): boolean => {
  if (mediaUrl.startsWith(`${click2ApiMediaBase()}/`)) return true;
  try {
    return isMetaMediaHost(new URL(mediaUrl).hostname);
  } catch {
    return false;
  }
};

/**
 * Media reference for a Cloud-API shaped message. Payloads may carry only a media
 * id, which is turned into the Click2API download URL for that id.
 */
export const mediaReferenceFromCloudMessage = (
  message: unknown,
): { url: string | null; mime: string } => {
  const record = (message ?? {}) as Record<string, unknown>;
  for (const kind of ["image", "document", "video", "audio"]) {
    const media = record[kind] as Record<string, unknown> | undefined;
    if (!media) continue;
    const link = [media.url, media.link].find(
      (value): value is string => typeof value === "string" && value !== "",
    );
    const mediaId = typeof media.id === "string" ? media.id : "";
    const mime = typeof media.mime_type === "string"
      ? media.mime_type
      : "image/jpeg";
    const byId = MEDIA_ID.test(mediaId)
      ? click2ApiMediaUrlForId(mediaId)
      : null;
    return { url: link ?? byId, mime };
  }
  return { url: null, mime: "image/jpeg" };
};

/**
 * Internal fetch helper. Caller must pass a URL already validated by
 * parseGovernedWhatsAppMediaUrl (HTTPS, allowlisted host, no credentials).
 */
const fetchValidatedHttpsResponse = async (
  validatedUrl: URL,
  providerHeaders: Record<string, string>,
  timeoutMs: number,
): Promise<Response> => {
  const allowlistedHost = validatedUrl.hostname.toLowerCase();
  const hostAllowed = configuredWhatsAppMediaHostSuffixes().some(
    (suffix) =>
      allowlistedHost === suffix || allowlistedHost.endsWith(`.${suffix}`),
  );
  if (!hostAllowed || validatedUrl.protocol !== "https:") {
    throw new Error("MEDIA_HOST_NOT_ALLOWED");
  }
  // URL validated above (HTTPS + allowlisted host + no credentials in parseGovernedWhatsAppMediaUrl).
  return await fetch(validatedUrl.toString(), {
    headers: providerHeaders,
    redirect: "manual",
    signal: AbortSignal.timeout(timeoutMs),
  });
};

/**
 * Downloads governed WhatsApp media after HTTPS/host/credential validation.
 * Redirects are rejected; only the validated URL is fetched. skipcq: JS-R1005
 */
// skipcq: JS-R1005
export const DEFAULT_MEDIA_FETCH_TIMEOUT_MS = 20_000;

export const downloadGovernedWhatsAppMedia = async (
  mediaUrl: string,
  maxBytes: number,
  timeoutMs: number = DEFAULT_MEDIA_FETCH_TIMEOUT_MS,
): Promise<GovernedMediaPayload> => {
  const budgetMs = Math.max(
    1,
    Math.min(timeoutMs, DEFAULT_MEDIA_FETCH_TIMEOUT_MS),
  );
  const fetchOk = async (url: URL): Promise<Response> => {
    const response = await fetchValidatedHttpsResponse(
      url,
      providerHeadersForMediaHost(url.hostname),
      budgetMs,
    );
    if (response.status >= 300 && response.status < 400) {
      throw new Error("MEDIA_REDIRECT_NOT_ALLOWED");
    }
    if (!response.ok) throw new Error(`MEDIA_DOWNLOAD_${response.status}`);
    return response;
  };

  const requestUrl = resolveWhatsAppMediaRequestUrl(
    parseGovernedWhatsAppMediaUrl(mediaUrl),
  );
  let mediaResponse = await fetchOk(requestUrl);
  // A media-id lookup may answer with a link instead of the file. Only a
  // Click2API link is followed; anything else is reported, never guessed.
  if (
    isClick2ApiMediaHost(requestUrl.hostname) &&
    mediaResponse.headers.get("content-type")?.startsWith("application/json")
  ) {
    const body = await mediaResponse.json().catch(() => null) as
      | { url?: unknown }
      | null;
    const link = typeof body?.url === "string" ? body.url : "";
    const linkUrl = link ? parseGovernedWhatsAppMediaUrl(link) : null;
    if (!linkUrl || !isClick2ApiMediaHost(linkUrl.hostname)) {
      throw new Error("MEDIA_ID_LINK_UNSUPPORTED");
    }
    mediaResponse = await fetchOk(linkUrl);
  }

  const declaredLength = Number(mediaResponse.headers.get("content-length"));
  if (Number.isFinite(declaredLength) && declaredLength > maxBytes) {
    throw new Error("MEDIA_TOO_LARGE");
  }

  const mime =
    (mediaResponse.headers.get("content-type") || "application/octet-stream")
      .split(";")[0]
      .trim()
      .toLowerCase();
  const bytes = await readBoundedResponseBody(mediaResponse, maxBytes);
  return { bytes, mime };
};
