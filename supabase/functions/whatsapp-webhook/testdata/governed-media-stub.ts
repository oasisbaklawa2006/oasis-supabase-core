/**
 * Test-only stand-in for the governed media downloader. The query string keeps the import map
 * from remapping this import back onto the stub.
 */
import { downloadGovernedWhatsAppMedia as governedDownload } from "../../_shared/whatsappGovernedMediaFetch.ts?real";

export * from "../../_shared/whatsappGovernedMediaFetch.ts?real";

export async function downloadGovernedWhatsAppMedia(mediaUrl: string, maxBytes: number) {
  const url = new URL(mediaUrl);
  if (Deno.env.get("WEBHOOK_MOCK_ALLOW_LOOPBACK_MEDIA") !== "1" || url.hostname !== "127.0.0.1") {
    return await governedDownload(mediaUrl, maxBytes);
  }
  // Only the harness's loopback fixture: nothing but the port is taken from the payload.
  const response = await fetch(`http://127.0.0.1:${Number(url.port)}/fixture.png`);
  return { bytes: new Uint8Array(await response.arrayBuffer()), mime: "image/png" };
}
