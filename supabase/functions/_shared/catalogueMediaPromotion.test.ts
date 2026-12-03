import {
  attemptPromotedPath,
  confirmStorageCopy,
  definiteClaimRefusal,
  isCanonicalSupabaseOrigin,
  isGovernedStagingPath,
  planPromotion,
  publicUrlFor,
} from "./catalogueMediaPromotion.ts";

const ID = "d0000000-0000-0000-0000-000000000001";
const PRODUCT = "b0000000-0000-0000-0000-000000000001";
const draft = (
  over: Record<string, unknown> = {},
  payload: Record<string, unknown> = {},
) => ({
  id: ID,
  status: "pending_approval",
  operation: "create",
  submitted_by: "c0000000-0000-0000-0000-000000000001",
  payload: {
    product_id: PRODUCT,
    storagePath: "products/SKU-1/submissions/a.JPG",
    ...payload,
  },
  ...over,
});

Deno.test("plans a deterministic per-draft promoted path", () => {
  const r = planPromotion(draft());
  if (!r.ok) throw new Error("expected plan");
  if (r.plan.promotedPath !== `products/${PRODUCT}/promoted/${ID}.jpg`) {
    throw new Error(r.plan.promotedPath);
  }
  if (r.plan.stagingPath !== "products/SKU-1/submissions/a.JPG") {
    throw new Error("staging path");
  }
});

Deno.test("accepts snake_case storage_path too", () => {
  const r = planPromotion(
    draft({}, {
      storagePath: undefined,
      storage_path: "products/SKU-1/submissions/a.png",
    }),
  );
  if (!r.ok) throw new Error("expected plan");
});

Deno.test("refuses anything but a pending create draft", () => {
  for (
    const over of [{ status: "approved" }, { operation: "update" }, {
      id: "not-a-uuid",
    }]
  ) {
    const r = planPromotion(draft(over));
    if (r.ok || r.reason !== "draft_not_pending_create") {
      throw new Error(JSON.stringify(over));
    }
  }
});

Deno.test("refuses missing, legacy-layout, traversal and malformed staging paths", () => {
  const cases: [Record<string, unknown>, string][] = [
    [{ storagePath: undefined }, "no_staged_object"],
    [{ storagePath: "products/SKU-1/raw/a.jpg" }, "bad_staging_path"],
    [{ storagePath: "products/../x/submissions/a.jpg" }, "bad_staging_path"],
    [{ storagePath: "products/SKU-1/submissions/a/b.jpg" }, "bad_staging_path"],
    [
      { storagePath: "products/SKU-1/submissions/a.exe" },
      "unsupported_extension",
    ],
    [{ product_id: "nope" }, "bad_product_id"],
    [{ fileUrl: "https://example.com/a.jpg" }, "already_has_file_url"],
  ];
  for (const [payload, reason] of cases) {
    const r = planPromotion(draft({}, payload));
    if (r.ok || r.reason !== reason) {
      throw new Error(`${JSON.stringify(payload)} -> ${JSON.stringify(r)}`);
    }
  }
});

Deno.test("staging path guard and public URL shape", () => {
  if (!isGovernedStagingPath("products/a/submissions/b.jpg")) {
    throw new Error("valid");
  }
  if (isGovernedStagingPath("products/a/submissions/")) {
    throw new Error("empty file");
  }
  const url = publicUrlFor(
    "https://p.supabase.co/",
    "products/x/promoted/y.jpg",
  );
  if (
    url !==
      "https://p.supabase.co/storage/v1/object/public/product-media/products/x/promoted/y.jpg"
  ) throw new Error(url);
});

Deno.test("normalises mixed-case uuids to the lower-case path PostgreSQL computes", () => {
  const upper = planPromotion(
    draft({ id: ID.toUpperCase() }, { product_id: PRODUCT.toUpperCase() }),
  );
  const lower = planPromotion(draft());
  if (!upper.ok || !lower.ok) throw new Error("expected plans");
  if (upper.plan.promotedPath !== lower.plan.promotedPath) {
    throw new Error(upper.plan.promotedPath);
  }
  if (upper.plan.promotedPath !== upper.plan.promotedPath.toLowerCase()) {
    throw new Error("not lower-case");
  }
});

Deno.test("successor claims never reuse a previous cleanup target", () => {
  const r = planPromotion(draft());
  if (!r.ok) throw new Error("expected plan");
  const a = "a0000000-0000-0000-0000-000000000001";
  const b = "a0000000-0000-0000-0000-000000000002";
  const first = attemptPromotedPath(r.plan.promotedPath, a);
  const second = attemptPromotedPath(r.plan.promotedPath, b);
  if (first !== `products/${PRODUCT}/promoted/${ID}/${a}.jpg`) {
    throw new Error("wrong first key");
  }
  if (second !== `products/${PRODUCT}/promoted/${ID}/${b}.jpg`) {
    throw new Error("wrong successor key");
  }
  if (attemptPromotedPath(r.plan.promotedPath, "../bad") !== null) {
    throw new Error("invalid token accepted");
  }
  if (
    publicUrlFor("https://p.supabase.co", first) ===
      publicUrlFor("https://p.supabase.co", second)
  ) {
    throw new Error("cleanup target reused");
  }
});

Deno.test("ambiguous Storage outcomes never confirm a copy", async () => {
  if (await confirmStorageCopy(() => Promise.resolve(false))) {
    throw new Error("errored copy confirmed");
  }
  if (
    await confirmStorageCopy(() => Promise.reject(new Error("lost response")))
  ) {
    throw new Error("lost response confirmed");
  }
  if (!await confirmStorageCopy(() => Promise.resolve(true))) {
    throw new Error("successful copy not confirmed");
  }
});

Deno.test("promotion rejects noncanonical project origins before acquiring a claim", () => {
  if (!isCanonicalSupabaseOrigin("https://preview.supabase.co")) {
    throw new Error("canonical origin refused");
  }
  for (
    const url of [
      "http://preview.supabase.co",
      "https://PREVIEW.supabase.co",
      "https://preview.supabase.co:443",
      "https://preview.supabase.co/path",
      "https://custom.example.com",
    ]
  ) {
    if (isCanonicalSupabaseOrigin(url)) {
      throw new Error("noncanonical origin accepted");
    }
  }
});

Deno.test("only explicit database provenance refusals are definite", () => {
  const message = "Staged object owner does not match the draft submitter";
  if (definiteClaimRefusal({ code: "P0001", message }) !== message) {
    throw new Error("known provenance refusal not recognized");
  }
  for (
    const error of [
      { code: "", message },
      { code: "P0001", message: "unexpected database error" },
      { code: "57014", message: "canceling statement due to timeout" },
      { message: "Failed to fetch" },
    ]
  ) {
    if (definiteClaimRefusal(error) !== null) {
      throw new Error("ambiguous response classified as definite");
    }
  }
});
