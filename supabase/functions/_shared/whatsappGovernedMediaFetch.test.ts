import {
  parseGovernedWhatsAppMediaUrl,
} from "./whatsappGovernedMediaFetch.ts";

Deno.test("parseGovernedWhatsAppMediaUrl rejects non-https URLs", () => {
  let threw = false;
  try {
    parseGovernedWhatsAppMediaUrl("http://lookaside.fbsbx.com/media");
  } catch {
    threw = true;
  }
  if (!threw) throw new Error("expected protocol rejection");
});

Deno.test("parseGovernedWhatsAppMediaUrl rejects credentialed URLs", () => {
  let threw = false;
  try {
    parseGovernedWhatsAppMediaUrl("https://user:pass@click2api.in/media");
  } catch {
    threw = true;
  }
  if (!threw) throw new Error("expected credential rejection");
});

Deno.test("parseGovernedWhatsAppMediaUrl accepts allowlisted host", () => {
  const url = parseGovernedWhatsAppMediaUrl("https://lookaside.fbsbx.com/whatsapp/media/1");
  if (url.hostname !== "lookaside.fbsbx.com") throw new Error("unexpected host");
});

Deno.test("parseGovernedWhatsAppMediaUrl accepts Supabase project storage host", () => {
  const prior = Deno.env.get("SUPABASE_URL");
  Deno.env.set("SUPABASE_URL", "https://evmeoljyrvfiidxqzpya.supabase.co");
  try {
    const url = parseGovernedWhatsAppMediaUrl(
      "https://evmeoljyrvfiidxqzpya.supabase.co/storage/v1/object/public/wa-stage1b-cert/fixture.png",
    );
    if (url.hostname !== "evmeoljyrvfiidxqzpya.supabase.co") throw new Error("unexpected host");
  } finally {
    if (prior === undefined) Deno.env.delete("SUPABASE_URL");
    else Deno.env.set("SUPABASE_URL", prior);
  }
});

Deno.test("downloadGovernedWhatsAppMedia honours a caller timeout and never exceeds the default", async () => {
  const { downloadGovernedWhatsAppMedia } = await import(
    "./whatsappGovernedMediaFetch.ts"
  );
  const priorFetch = globalThis.fetch;
  const seen: AbortSignal[] = [];
  globalThis.fetch = ((_input: unknown, init?: RequestInit) => {
    const signal = init?.signal as AbortSignal;
    seen.push(signal);
    return new Promise<Response>((_resolve, reject) => {
      signal.addEventListener("abort", () => reject(signal.reason), {
        once: true,
      });
    });
  }) as typeof fetch;
  try {
    const started = Date.now();
    let failed = false;
    try {
      await downloadGovernedWhatsAppMedia(
        "https://lookaside.fbsbx.com/m/1",
        1024,
        40,
      );
    } catch {
      failed = true;
    }
    if (!failed) {
      throw new Error("a stalled fetch must be aborted at the caller timeout");
    }
    if (Date.now() - started > 2_000) {
      throw new Error("caller timeout was not applied");
    }
    if (seen.length !== 1) throw new Error("exactly one fetch expected");
  } finally {
    globalThis.fetch = priorFetch;
  }
});

const withEnvAndFetch = async (
  env: Record<string, string>,
  run: (seen: { url: string; headers: Headers }[]) => Promise<void>,
) => {
  const names = [
    "WHATSAPP_ACCESS_TOKEN",
    "CLICK2API_API_KEY",
    "CLICK2API_ACCESS_TOKEN",
  ];
  const prior = names.map((n) => [n, Deno.env.get(n)] as const);
  for (const n of names) Deno.env.delete(n);
  for (const [k, v] of Object.entries(env)) Deno.env.set(k, v);
  const priorFetch = globalThis.fetch;
  const seen: { url: string; headers: Headers }[] = [];
  globalThis.fetch = ((input: unknown, init?: RequestInit) => {
    seen.push({ url: String(input), headers: new Headers(init?.headers) });
    return Promise.resolve(
      new Response(new Uint8Array([1, 2, 3]), {
        status: 200,
        headers: { "content-type": "image/jpeg" },
      }),
    );
  }) as typeof fetch;
  try {
    await run(seen);
  } finally {
    globalThis.fetch = priorFetch;
    for (const n of names) Deno.env.delete(n);
    for (const [k, v] of prior) if (v !== undefined) Deno.env.set(k, v);
  }
};

Deno.test("a Meta media URL with an id is fetched through Click2API", async () => {
  const { downloadGovernedWhatsAppMedia } = await import(
    "./whatsappGovernedMediaFetch.ts"
  );
  await withEnvAndFetch(
    { CLICK2API_API_KEY: "c2a-key", CLICK2API_ACCESS_TOKEN: "c2a-token" },
    async (seen) => {
      await downloadGovernedWhatsAppMedia(
        "https://lookaside.fbsbx.com/whatsapp_business/attachments/?mid=123",
        1024,
      );
      if (seen.length !== 1) throw new Error("exactly one fetch expected");
      if (seen[0].url !== "https://crm.click2api.in/api/v1/123") {
        throw new Error(`unexpected URL ${seen[0].url}`);
      }
      if (seen[0].headers.get("authorization") !== "Bearer c2a-token") {
        throw new Error("Click2API bearer expected");
      }
    },
  );
});

Deno.test("a Meta URL without an id keeps Meta-only credentials", async () => {
  const { downloadGovernedWhatsAppMedia } = await import(
    "./whatsappGovernedMediaFetch.ts"
  );
  await withEnvAndFetch(
    {
      WHATSAPP_ACCESS_TOKEN: "meta-test-token",
      CLICK2API_API_KEY: "c2a-key",
      CLICK2API_ACCESS_TOKEN: "c2a-token",
    },
    async (seen) => {
      await downloadGovernedWhatsAppMedia(
        "https://lookaside.fbsbx.com/whatsapp/media/1",
        1024,
      );
      if (seen[0].headers.get("authorization") !== "Bearer meta-test-token") {
        throw new Error("Meta bearer token must be attached");
      }
      if (seen[0].headers.get("apikey") !== null) {
        throw new Error("Click2API key must never reach Meta hosts");
      }
    },
  );
});

Deno.test("a media link from a non-Click2API host is refused", async () => {
  const { downloadGovernedWhatsAppMedia } = await import(
    "./whatsappGovernedMediaFetch.ts"
  );
  await withEnvAndFetch({ CLICK2API_ACCESS_TOKEN: "c2a-token" }, async () => {
    globalThis.fetch = (() =>
      Promise.resolve(
        new Response(
          JSON.stringify({ url: "https://lookaside.fbsbx.com/x" }),
          { headers: { "content-type": "application/json" } },
        ),
      )) as typeof fetch;
    let code = "";
    try {
      await downloadGovernedWhatsAppMedia(
        "https://crm.click2api.in/api/v1/123",
        1024,
      );
    } catch (error) {
      code = (error as Error).message;
    }
    if (code !== "MEDIA_ID_LINK_UNSUPPORTED") throw new Error(code);
  });
});

Deno.test("a cloud message with only a media id gets a download URL", async () => {
  const { mediaReferenceFromCloudMessage } = await import(
    "./whatsappGovernedMediaFetch.ts"
  );
  const voice = mediaReferenceFromCloudMessage({
    audio: { id: "555", mime_type: "audio/ogg" },
  });
  if (voice.url !== "https://crm.click2api.in/api/v1/555") {
    throw new Error(`unexpected URL ${voice.url}`);
  }
  if (voice.mime !== "audio/ogg") throw new Error("mime lost");
  const bad = mediaReferenceFromCloudMessage({ image: { id: "../secrets" } });
  if (bad.url !== null) throw new Error("non-numeric ids must be ignored");
});

Deno.test("click2api.in download keeps the Click2API headers and never gets the Meta token", async () => {
  const { downloadGovernedWhatsAppMedia } = await import(
    "./whatsappGovernedMediaFetch.ts"
  );
  await withEnvAndFetch(
    {
      WHATSAPP_ACCESS_TOKEN: "meta-test-token",
      CLICK2API_API_KEY: "c2a-key",
      CLICK2API_ACCESS_TOKEN: "c2a-token",
    },
    async (seen) => {
      await downloadGovernedWhatsAppMedia(
        "https://media.click2api.in/file/1",
        1024,
      );
      const headers = seen[0].headers;
      if (headers.get("apikey") !== "c2a-key") {
        throw new Error("Click2API apikey header expected");
      }
      if (headers.get("authorization") !== "Bearer c2a-token") {
        throw new Error("Click2API bearer expected, not the Meta token");
      }
    },
  );
});

Deno.test("providerHeadersForMediaHost scopes credentials by host", async () => {
  const { providerHeadersForMediaHost } = await import(
    "./whatsappGovernedMediaFetch.ts"
  );
  await withEnvAndFetch({ WHATSAPP_ACCESS_TOKEN: "meta-test-token" }, () => {
    if (providerHeadersForMediaHost("graph.facebook.com").Authorization !==
      "Bearer meta-test-token") throw new Error("graph host needs Meta token");
    if (Object.keys(providerHeadersForMediaHost("example.supabase.co")).length) {
      throw new Error("other hosts must not receive provider credentials");
    }
    if (Object.keys(providerHeadersForMediaHost("evil-lookaside.fbsbx.com.example.com")).length) {
      throw new Error("lookalike hosts must not receive the Meta token");
    }
    return Promise.resolve();
  });
});

Deno.test("an oversized media-id lookup answer is refused", async () => {
  const { downloadGovernedWhatsAppMedia } = await import(
    "./whatsappGovernedMediaFetch.ts"
  );
  const original = globalThis.fetch;
  globalThis.fetch = (() =>
    Promise.resolve(
      new Response(JSON.stringify({ url: "x".repeat(70 * 1024) }), {
        headers: { "content-type": "application/json" },
      }),
    )) as typeof fetch;
  try {
    let code = "";
    try {
      await downloadGovernedWhatsAppMedia("https://crm.click2api.in/api/v1/123", 1024);
    } catch (error) {
      code = (error as Error).message;
    }
    if (code !== "MEDIA_TOO_LARGE") throw new Error(`expected MEDIA_TOO_LARGE, got ${code}`);
  } finally {
    globalThis.fetch = original;
  }
});
