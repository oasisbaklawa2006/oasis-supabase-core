import {
  assertIssuedFinalInvoice,
  assertIssuedProformaInvoice,
  bucketForDocumentType,
  CUSTOMER_DOCUMENT_MAX_BYTES,
  customerDocumentObjectPath,
  normalizeProducerUuid,
  parseProducerRequestBody,
  pdfSafeText,
  ProducerError,
  registerCustomerDocumentArtifact,
  renderFinalInvoicePdf,
  validateCustomerPdfBytes,
} from "./customerDocumentArtifactProducer.ts";

// skipcq: JS-0067
function assert(
  condition: unknown,
  message = "assertion failed",
): asserts condition {
  if (!condition) throw new Error(message);
}

// skipcq: JS-0067
function assertThrows(fn: () => unknown, pattern: RegExp) {
  try {
    fn();
  } catch (error) {
    assert(
      error instanceof Error && pattern.test(error.message),
      `unexpected error: ${String(error)}`,
    );
    return;
  }
  throw new Error("expected function to throw");
}

const companyId = "aaaaaaaa-bbbb-4ccc-dddd-eeeeeeeeeeee";
const documentId = "11111111-2222-4333-8444-555555555555";

assert(
  customerDocumentObjectPath(companyId, documentId) ===
    `${companyId}/${documentId}.pdf`,
  "object path uses company and document uuid",
);
assert(
  bucketForDocumentType("FINAL_INVOICE") === "final-invoices",
  "final bucket",
);
assert(
  bucketForDocumentType("PROFORMA_INVOICE") === "proforma-invoices",
  "proforma bucket",
);

const parsed = parseProducerRequestBody({
  document_id: documentId.toUpperCase(),
  document_type: "FINAL_INVOICE",
});
assert(parsed.document_id === normalizeProducerUuid(documentId), "parsed id is lowercase");

assert(pdfSafeText("Price ₹99") === "Price Rs.99", "rupee symbol is WinAnsi-safe");
assert(
  pdfSafeText("Frozen at issue — quantities from dispatch receipt.")
    .includes("\u2014"),
  "em dash survives WinAnsi normalization",
);
assert(
  pdfSafeText("Price €49™") === "Price €49™",
  "euro and trademark remain renderable",
);
assert(
  pdfSafeText("Baker\u2019s dozen") === "Baker\u2019s dozen",
  "typographic apostrophe remains renderable",
);
assert(
  pdfSafeText("Line one\nLine two") === "Line one Line two",
  "newlines collapse to a single row width",
);

assertThrows(
  () => pdfSafeText("मिठाई box"),
  /PDF_TEXT_UNSUPPORTED/,
);

const parsedMixed = parseProducerRequestBody({
  document_id: "A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11",
  document_type: "FINAL_INVOICE",
});
assert(
  parsedMixed.document_id === "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11",
  "mixed-case UUID input normalizes",
);

assertThrows(
  () => parseProducerRequestBody({ document_id: "not-uuid", document_type: "FINAL_INVOICE" }),
  /INVALID_REQUEST/,
);
assertThrows(
  () => parseProducerRequestBody({ document_id: documentId, document_type: "SALES_ORDER" }),
  /UNSUPPORTED_DOCUMENT_TYPE/,
);

assertThrows(
  () => assertIssuedFinalInvoice({
    id: documentId,
    company_id: companyId,
    invoice_number: "INV-1",
    invoice_date: "2026-01-01",
    currency: "INR",
    taxable_total: 1,
    tax_total: 0,
    gross_total: 1,
    status: "VOIDED_BY_COMPENSATING_DOCUMENT",
    business_name: "Test",
    order_number: "SO-1",
    lines: [],
  }),
  /DOCUMENT_NOT_ISSUED/,
);

assertThrows(
  () => assertIssuedProformaInvoice({
    id: documentId,
    company_id: companyId,
    customer_visible_pi_number: "PI2026/01-001",
    issued_at: "2026-01-01",
    status: "CANCELLED",
    order_number: "SO-1",
    frozen_commercial_snapshot: { sales_order_value: 100, lines: [] },
  }),
  /DOCUMENT_NOT_ISSUED/,
);

const tiny = new Uint8Array([0]);
assertThrows(() => validateCustomerPdfBytes(tiny), /PDF_INVALID/);

const validHeader = new Uint8Array(8);
validHeader.set([0x25, 0x50, 0x44, 0x46, 0x2d]); // %PDF-
validateCustomerPdfBytes(validHeader);

const tooLarge = new Uint8Array(CUSTOMER_DOCUMENT_MAX_BYTES + 1);
tooLarge.set([0x25, 0x50, 0x44, 0x46, 0x2d]);
assertThrows(() => validateCustomerPdfBytes(tooLarge), /PDF_TOO_LARGE/);

const footnotePdf = await renderFinalInvoicePdf({
  id: documentId,
  company_id: companyId,
  invoice_number: "INV-DASH",
  invoice_date: "2026-12-20",
  currency: "INR",
  taxable_total: 100,
  tax_total: 18,
  gross_total: 118,
  status: "ISSUED",
  business_name: "Fixture Co",
  order_number: "OB-100",
  lines: [{
    description: "Item — special",
    sku: "BK-1",
    actual_dispatch_qty: 1,
    uom: "CTN",
    unit_price: 100,
    line_total: 100,
  }],
});
validateCustomerPdfBytes(footnotePdf);

const pdfBytes = await renderFinalInvoicePdf({
  id: documentId,
  company_id: companyId,
  invoice_number: "INV-TEST",
  invoice_date: "2026-12-20",
  currency: "INR",
  taxable_total: 100,
  tax_total: 18,
  gross_total: 118,
  status: "ISSUED",
  business_name: "Fixture Co",
  order_number: "OB-100",
  lines: [{
    description: "Baklawa",
    sku: "BK-1",
    actual_dispatch_qty: 2,
    uom: "CTN",
    unit_price: 50,
    line_total: 100,
  }],
});
assert(pdfBytes.byteLength > 100, "pdf renders");
validateCustomerPdfBytes(pdfBytes);

const rupeePdf = await renderFinalInvoicePdf({
  id: documentId,
  company_id: companyId,
  invoice_number: "INV-RUPEE",
  invoice_date: "2026-12-20",
  currency: "INR",
  taxable_total: 100,
  tax_total: 18,
  gross_total: 118,
  status: "ISSUED",
  business_name: "₹ Sweet Traders",
  order_number: "OB-100",
  lines: [{
    description: "Line with ₹ in label",
    sku: "BK-1",
    actual_dispatch_qty: 1,
    uom: "CTN",
    unit_price: 100,
    line_total: 100,
  }],
});
validateCustomerPdfBytes(rupeePdf);

const manyLines = Array.from({ length: 40 }, (_, i) => ({
  description: `Line item ${i + 1}`,
  sku: `SKU-${i + 1}`,
  actual_dispatch_qty: 1,
  uom: "CTN",
  unit_price: 10,
  line_total: 10,
}));
const paginatedPdf = await renderFinalInvoicePdf({
  id: documentId,
  company_id: companyId,
  invoice_number: "INV-MANY",
  invoice_date: "2026-12-20",
  currency: "INR",
  taxable_total: 400,
  tax_total: 72,
  gross_total: 472,
  status: "ISSUED",
  business_name: "Fixture Co",
  order_number: "OB-100",
  lines: manyLines,
});
assert(paginatedPdf.byteLength > pdfBytes.byteLength, "many-line invoice paginates");
validateCustomerPdfBytes(paginatedPdf);

type MockState = {
  artifacts: Record<string, unknown>[];
  objects: Map<string, Uint8Array>;
  uploadCalls: number;
  removeCalls: string[];
};

function mockAdmin(state: MockState) {
  return {
    storage: {
      from: (_bucket: string) => ({
        upload: async (path: string, body: Uint8Array) => {
          state.uploadCalls += 1;
          if (state.objects.has(path)) {
            return { error: { message: "The resource already exists" } };
          }
          state.objects.set(path, body);
          return { error: null };
        },
        download: async (path: string) => {
          const bytes = state.objects.get(path);
          if (!bytes) return { data: null, error: { message: "missing" } };
          const slice = bytes.slice();
          return { data: new Blob([slice]), error: null };
        },
        remove: async (paths: string[]) => {
          state.removeCalls.push(...paths);
          for (const p of paths) state.objects.delete(p);
          return { error: null };
        },
      }),
    },
    from: (table: string) => {
      if (table !== "customer_document_artifacts") throw new Error("unexpected table");
      return {
        select: (_cols: string) => ({
          eq: (col: string, val: string) => ({
            eq: (col2: string, val2: string) => ({
              maybeSingle: async () => {
                const row = state.artifacts.find((r) =>
                  r[col] === val && r[col2] === val2
                );
                return { data: row ?? null, error: null };
              },
            }),
          }),
        }),
        insert: async (row: Record<string, unknown>) => {
          const key = `${row.document_type}:${row.document_id}`;
          if (state.artifacts.some((r) =>
            `${r.document_type}:${r.document_id}` === key
          )) {
            return { error: { message: "dup", code: "23505" } };
          }
          state.artifacts.push(row);
          return { error: null };
        },
      };
    },
  };
}

const path = customerDocumentObjectPath(companyId, documentId);
const state: MockState = {
  artifacts: [],
  objects: new Map(),
  uploadCalls: 0,
  removeCalls: [],
};

const first = await registerCustomerDocumentArtifact({
  admin: mockAdmin(state) as never,
  bucket: "final-invoices",
  objectPath: path,
  documentType: "FINAL_INVOICE",
  documentId,
  companyId,
  pdfBytes,
});
assert(first.idempotent === false, "first registration is not idempotent");

const second = await registerCustomerDocumentArtifact({
  admin: mockAdmin(state) as never,
  bucket: "final-invoices",
  objectPath: path,
  documentType: "FINAL_INVOICE",
  documentId,
  companyId,
  pdfBytes,
});
assert(second.idempotent === true, "second registration is idempotent");

const failDocId = "22222222-2222-4333-8444-555555555555";
const failState: MockState = {
  artifacts: [],
  objects: new Map(),
  uploadCalls: 0,
  removeCalls: [],
};
const failingAdmin = mockAdmin(failState);
const baseTable = failingAdmin.from("customer_document_artifacts");
failingAdmin.from = (table: string) => {
  if (table === "customer_document_artifacts") {
    return {
      ...baseTable,
      insert: async () => ({ error: { message: "fail", code: "XX000" } }),
    };
  }
  return mockAdmin(failState).from(table);
};

let registrationFailed = false;
try {
  await registerCustomerDocumentArtifact({
    admin: failingAdmin as never,
    bucket: "final-invoices",
    objectPath: customerDocumentObjectPath(companyId, failDocId),
    documentType: "FINAL_INVOICE",
    documentId: failDocId,
    companyId,
    pdfBytes,
  });
} catch (error) {
  registrationFailed = error instanceof ProducerError &&
    error.code === "ARTIFACT_REGISTRATION_FAILED";
}
assert(registrationFailed, "registration failure surfaces as ProducerError");
assert(
  failState.removeCalls.length === 0,
  "uncertain registration failure must not delete the storage object",
);

const orphanDocId = "33333333-3333-4333-8444-555555555555";
const orphanPath = customerDocumentObjectPath(companyId, orphanDocId);
const orphanState: MockState = {
  artifacts: [],
  objects: new Map([[orphanPath, pdfBytes]]),
  uploadCalls: 0,
  removeCalls: [],
};
const recovered = await registerCustomerDocumentArtifact({
  admin: mockAdmin(orphanState) as never,
  bucket: "final-invoices",
  objectPath: orphanPath,
  documentType: "FINAL_INVOICE",
  documentId: orphanDocId,
  companyId,
  pdfBytes,
});
assert(recovered.idempotent === false, "orphan object recovery registers the row");
assert(orphanState.artifacts.length === 1, "artifact row inserted after orphan recovery");

const verifyDocId = "44444444-4444-4333-8444-555555555555";
const verifyPath = customerDocumentObjectPath(companyId, verifyDocId);
const verifyState: MockState = {
  artifacts: [],
  objects: new Map(),
  uploadCalls: 0,
  removeCalls: [],
};
let downloadAttempts = 0;
const verifyAdmin = mockAdmin(verifyState);
const verifyBucket = verifyAdmin.storage.from("final-invoices");
verifyAdmin.storage.from = (_bucket: string) => ({
  ...verifyBucket,
  download: async (path: string) => {
    downloadAttempts += 1;
    if (downloadAttempts === 1) {
      return { data: null, error: { message: "transient read failure" } };
    }
    return verifyBucket.download(path);
  },
});

let verifyFailed = false;
try {
  await registerCustomerDocumentArtifact({
    admin: verifyAdmin as never,
    bucket: "final-invoices",
    objectPath: verifyPath,
    documentType: "FINAL_INVOICE",
    documentId: verifyDocId,
    companyId,
    pdfBytes,
  });
} catch (error) {
  verifyFailed = error instanceof ProducerError &&
    error.code === "UPLOAD_VERIFICATION_FAILED";
}
assert(verifyFailed, "failed post-upload verification surfaces UPLOAD_VERIFICATION_FAILED");
assert(verifyState.objects.has(verifyPath), "uploaded object kept when verification download fails");
assert(verifyState.removeCalls.length === 0, "verification download failure must not remove storage");

console.log("customerDocumentArtifactProducer.test.ts: all assertions passed");