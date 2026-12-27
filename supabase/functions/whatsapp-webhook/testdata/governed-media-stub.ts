/**
 * Test-only stand-in for the governed media downloader. The query string keeps the import map
 * from remapping this import back onto the stub.
 */
import { downloadGovernedWhatsAppMedia as governedDownload } from "../../_shared/whatsappGovernedMediaFetch.ts?real";

export * from "../../_shared/whatsappGovernedMediaFetch.ts?real";

export async function downloadGovernedWhatsAppMedia(mediaUrl: string, maxBytes: number) {
  // The fixture address comes from the test's env, never from the payload.
  const fixture = Deno.env.get("WEBHOOK_MOCK_MEDIA_FIXTURE_URL");
  if (!fixture || mediaUrl !== fixture) return await governedDownload(mediaUrl, maxBytes);
  const response = await fetch(fixture);
  return { bytes: new Uint8Array(await response.arrayBuffer()), mime: "image/png" };
}
