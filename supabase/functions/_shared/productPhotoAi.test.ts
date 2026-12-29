import { assertEquals, assertStringIncludes } from "jsr:@std/assert@1";
import {
  cleanUpPhoto,
  type PhotoDeps,
  readPhotoRequest,
} from "./productPhotoAi.ts";

const PRODUCT = "7c000000-0000-4000-8000-000000000001";
const PNG = new Uint8Array([
  0x89,
  0x50,
  0x4e,
  0x47,
  0x0d,
  0x0a,
  0x1a,
  0x0a,
  1,
  2,
  3,
]);
const base64 = (bytes: Uint8Array) => btoa(String.fromCharCode(...bytes));
const valid = {
  productId: PRODUCT,
  operations: ["lighting_balance"],
  imageBase64: base64(PNG),
};
const RESULT = new Uint8Array([0xff, 0xd8, 0xff, 9, 9]);

function reply(over: Record<string, unknown> = {}, parts?: unknown[]) {
  return {
    status: 200,
    body: {
      modelVersion: "gemini-nano-banana-3",
      responseId: "response-1",
      usageMetadata: {
        promptTokenCount: 1300,
        candidatesTokenCount: 1600,
        thoughtsTokenCount: 80,
      },
      candidates: [{
        finishReason: "STOP",
        content: {
          parts: parts ??
            [{ inlineData: { mimeType: "image/jpeg", data: base64(RESULT) } }],
        },
      }],
      ...over,
    },
  };
}

function deps(over: Partial<PhotoDeps> = {}) {
  const calls: string[] = [];
  const settled: unknown[] = [];
  const sent: { model: string; body: unknown }[] = [];
  const value: PhotoDeps = {
    reserve: () => {
      calls.push("reserve");
      return Promise.resolve({
        id: "r1",
        model: "gemini-nano-banana-3",
        max_output_tokens: 4096,
      });
    },
    generate: (model, body) => {
      calls.push("generate");
      sent.push({ model, body });
      return Promise.resolve(reply());
    },
    settle: (args) => {
      calls.push("settle");
      settled.push(args);
      return Promise.resolve({
        status: args.outputTokens === null ? "held" : "settled",
        violation: null,
      });
    },
    ...over,
  };
  return { value, calls, settled, sent };
}

const request = () => {
  const parsed = readPhotoRequest(valid);
  if (!parsed) throw new Error("fixture is invalid");
  return parsed;
};

Deno.test("reads only a real photo, a product and allowed operations", () => {
  assertEquals(readPhotoRequest(valid)?.mimeType, "image/png");
  assertEquals(
    readPhotoRequest({ ...valid, operations: ["replace_logo"] }),
    null,
  );
  assertEquals(readPhotoRequest({ ...valid, operations: [] }), null);
  assertEquals(
    readPhotoRequest({
      ...valid,
      operations: ["lighting_balance", "lighting_balance"],
    }),
    null,
  );
  assertEquals(readPhotoRequest({ ...valid, productId: "x" }), null);
  assertEquals(
    readPhotoRequest({ ...valid, imageBase64: btoa("<svg></svg>") }),
    null,
  );
  assertEquals(readPhotoRequest({ ...valid, imageBase64: "%%%" }), null);
  assertEquals(
    readPhotoRequest({ ...valid, prompt: "make it bigger" }),
    null,
    "free text could ask for a changed product",
  );
  assertEquals(readPhotoRequest(null), null);
});

Deno.test("holds the money before the paid call and charges every output token", async () => {
  const d = deps();
  const result = await cleanUpPhoto(request(), d.value);
  assertEquals(d.calls, ["reserve", "generate", "settle"]);
  assertEquals(result, {
    ok: true,
    mimeType: "image/jpeg",
    imageBase64: base64(RESULT),
    model: "gemini-nano-banana-3",
  });
  const [settled] = d.settled as [Record<string, unknown>];
  assertEquals([settled.inputTokens, settled.outputTokens], [1300, 1680]);
  assertEquals(String(settled.outputSha256).length, 64);
});

Deno.test("sends the photo with the fidelity rules and only the chosen clean-up", async () => {
  const d = deps();
  await cleanUpPhoto(request(), d.value);
  const text = JSON.stringify(d.sent[0]);
  assertStringIncludes(text, "same number of pieces");
  assertStringIncludes(text, "Even out the lighting");
  assertEquals(text.includes("background"), false);
  assertStringIncludes(text, `"imageSize":"2K"`);
  // Google rejects the whole call with 400 if this model is given an output limit.
  assertEquals(text.includes("maxOutputTokens"), false);
  assertStringIncludes(text, `"responseModalities":["TEXT","IMAGE"]`);
});

Deno.test("says why the provider gave no photo", async () => {
  const reasons: unknown[] = [];
  const report = (reason: unknown) => void reasons.push(reason);
  const rejected = await cleanUpPhoto(
    request(),
    deps({
      report,
      generate: () =>
        Promise.resolve({
          status: 429,
          body: {
            error: {
              status: "RESOURCE_EXHAUSTED",
              message: "q".repeat(900),
            },
          },
        }),
    }).value,
  );
  assertEquals(rejected, {
    ok: false,
    status: 502,
    error: "The photo could not be cleaned up",
    providerStatus: 429,
  });
  await cleanUpPhoto(
    request(),
    deps({ report, generate: () => Promise.reject(new TypeError("x")) }).value,
  );
  await cleanUpPhoto(
    request(),
    deps({
      report,
      generate: () =>
        Promise.resolve(
          reply({ candidates: [{ finishReason: "IMAGE_SAFETY" }] }),
        ),
    }).value,
  );
  assertEquals(reasons, [
    { status: 429, code: "RESOURCE_EXHAUSTED", detail: "q".repeat(300) },
    { status: null, code: "TypeError", detail: null },
    { status: 200, code: "IMAGE_SAFETY", detail: null },
  ]);
});

Deno.test("makes no paid call when the budget refuses or cannot be read", async () => {
  for (
    const [reserve, status] of [
      [() => Promise.resolve({ refused: "disabled" as const }), 503],
      [() => Promise.resolve({ refused: "limit" as const }), 429],
      [() => Promise.resolve({ refused: "forbidden" as const }), 403],
      [() => Promise.resolve({ refused: "invalid" as const }), 400],
      [() => Promise.reject(new Error("down")), 503],
    ] as const
  ) {
    const d = deps({ reserve });
    const result = await cleanUpPhoto(request(), d.value);
    assertEquals(result.ok ? 200 : result.status, status);
    assertEquals(d.calls, []);
  }
});

Deno.test("keeps the full hold when the provider fails or its usage is missing", async () => {
  for (
    const generate of [
      () => Promise.reject(new Error("timeout")),
      () => Promise.resolve({ status: 500, body: null }),
      () => Promise.resolve(reply({ usageMetadata: undefined })),
    ]
  ) {
    const d = deps({ generate });
    const result = await cleanUpPhoto(request(), d.value);
    assertEquals(result.ok, false);
    assertEquals((d.settled[0] as Record<string, unknown>).outputTokens, null);
  }
});

Deno.test("charges but returns no photo when the answer has none, is cut short, or is only a draft", async () => {
  const image = { inlineData: { mimeType: "image/png", data: base64(PNG) } };
  const cases = [
    reply({}, [{ text: "I cannot do that" }]),
    reply({}, [{ ...image, thought: true }]),
    reply({}, [{
      inlineData: { mimeType: "image/png", data: btoa("not an image") },
    }]),
    reply({
      candidates: [{ finishReason: "MAX_TOKENS", content: { parts: [image] } }],
    }),
  ];
  for (const answer of cases) {
    const d = deps({ generate: () => Promise.resolve(answer) });
    const result = await cleanUpPhoto(request(), d.value);
    assertEquals(result.ok, false);
    assertEquals((d.settled[0] as Record<string, unknown>).outputTokens, 1680);
  }
});

Deno.test("returns no photo when the charge is not confirmed or breaks the budget", async () => {
  for (
    const settle of [
      () => Promise.reject(new Error("down")),
      () => Promise.resolve({ status: "held", violation: "model_mismatch" }),
    ]
  ) {
    const result = await cleanUpPhoto(request(), deps({ settle }).value);
    assertEquals(result.ok, false);
  }
});
