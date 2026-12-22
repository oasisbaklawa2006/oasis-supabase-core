import { PDFDocument, StandardFonts, rgb } from "https://esm.sh/pdf-lib@1.17.1";

export const CUSTOMER_DOCUMENT_MIN_BYTES = 1;
export const CUSTOMER_DOCUMENT_MAX_BYTES = 20 * 1024 * 1024;

export type ProducerDocumentType = "FINAL_INVOICE" | "PROFORMA_INVOICE";

export type FinalInvoiceFacts = {
  id: string;
  company_id: string;
  invoice_number: string;
  invoice_date: string;
  currency: string;
  taxable_total: number;
  tax_total: number;
  gross_total: number;
  status: string;
  business_name: string;
  order_number: string;
  lines: {
    description: string | null;
    sku: string | null;
    actual_dispatch_qty: number;
    uom: string;
    unit_price: number;
    line_total: number;
  }[];
};

export type ProformaInvoiceFacts = {
  id: string;
  company_id: string;
  customer_visible_pi_number: string | null;
  issued_at: string | null;
  status: string;
  order_number: string;
  frozen_commercial_snapshot: Record<string, unknown>;
};

const UUID_RE =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/** PostgreSQL UUID columns compare case-insensitively; paths and lookups use lowercase. */
export function normalizeProducerUuid(value: string): string {
  return value.trim().toLowerCase();
}

export function parseProducerRequestBody(raw: unknown): {
  document_id: string;
  document_type: ProducerDocumentType;
} {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    throw new ProducerError("INVALID_REQUEST", 400);
  }
  const body = raw as Record<string, unknown>;
  const document_id = typeof body.document_id === "string"
    ? body.document_id.trim()
    : "";
  const document_type = body.document_type;
  if (!UUID_RE.test(document_id)) {
    throw new ProducerError("INVALID_REQUEST", 400);
  }
  if (
    document_type !== "FINAL_INVOICE" && document_type !== "PROFORMA_INVOICE"
  ) {
    throw new ProducerError("UNSUPPORTED_DOCUMENT_TYPE", 400);
  }
  return { document_id: normalizeProducerUuid(document_id), document_type };
}

export class ProducerError extends Error {
  constructor(
    public readonly code: string,
    public readonly status: number,
  ) {
    super(code);
    this.name = "ProducerError";
  }
}

export function assertIssuedFinalInvoice(facts: FinalInvoiceFacts): void {
  if (facts.status !== "ISSUED") {
    throw new ProducerError("DOCUMENT_NOT_ISSUED", 409);
  }
}

export function assertIssuedProformaInvoice(facts: ProformaInvoiceFacts): void {
  if (facts.status !== "ISSUED") {
    throw new ProducerError("DOCUMENT_NOT_ISSUED", 409);
  }
}

export function customerDocumentObjectPath(
  companyId: string,
  documentId: string,
): string {
  return `${normalizeProducerUuid(companyId)}/${normalizeProducerUuid(documentId)}.pdf`;
}

export function bucketForDocumentType(
  documentType: ProducerDocumentType,
): "final-invoices" | "proforma-invoices" {
  return documentType === "FINAL_INVOICE"
    ? "final-invoices"
    : "proforma-invoices";
}

export function validateCustomerPdfBytes(bytes: Uint8Array): void {
  if (bytes.byteLength < CUSTOMER_DOCUMENT_MIN_BYTES) {
    throw new ProducerError("PDF_TOO_SMALL", 400);
  }
  if (bytes.byteLength > CUSTOMER_DOCUMENT_MAX_BYTES) {
    throw new ProducerError("PDF_TOO_LARGE", 400);
  }
  const header = new TextDecoder().decode(bytes.slice(0, 5));
  if (header !== "%PDF-") {
    throw new ProducerError("PDF_INVALID", 400);
  }
}

function fmtINR(value: number, currency: string): string {
  if (currency === "INR") {
    return "Rs. " +
      (value || 0).toLocaleString("en-IN", { maximumFractionDigits: 2 });
  }
  return `${currency} ${(value || 0).toFixed(2)}`;
}

function fmtDate(value: string | null): string {
  if (!value) return "-";
  return new Date(value).toLocaleDateString("en-IN", {
    day: "2-digit",
    month: "short",
    year: "numeric",
  });
}

/** Scripts that WinAnsi Helvetica cannot render; callers fail closed instead of silent glyphs. */
const NON_WIN_ANSI_SCRIPT_RE =
  /[\u0600-\u06FF\u0900-\u097F\u0980-\u09FF\u0B80-\u0BFF\u4E00-\u9FFF\u3040-\u30FF\uAC00-\uD7AF]/;

const PDF_HELVETICA_EXTRA_SCALARS = new Set([
  0x2013, // en dash
  0x2014, // em dash
  0x2018, // left single quotation mark
  0x2019, // right single quotation mark
  0x201c, // left double quotation mark
  0x201d, // right double quotation mark
  0x2026, // ellipsis
  0x20ac, // euro sign
  0x2122, // trade mark sign
]);

function isPdfHelveticaScalar(codePoint: number): boolean {
  if (codePoint === 0x20 || (codePoint >= 0x21 && codePoint <= 0x7e)) return true;
  if (codePoint >= 0xa0 && codePoint <= 0xff) return true;
  return PDF_HELVETICA_EXTRA_SCALARS.has(codePoint);
}

/** Standard Helvetica fonts are WinAnsi-limited; keep invoice text renderable. */
export function pdfSafeText(text: string): string {
  let normalized = text.replace(/\u20B9/g, "Rs.");
  normalized = normalized.replace(/[\r\n\t]+/g, " ");
  if (NON_WIN_ANSI_SCRIPT_RE.test(normalized)) {
    throw new ProducerError("PDF_TEXT_UNSUPPORTED", 422);
  }
  let out = "";
  for (const char of normalized) {
    const cp = char.codePointAt(0) ?? 0;
    out += isPdfHelveticaScalar(cp) ? char : "?";
  }
  return out;
}

type PdfFontBundle = {
  helv: Awaited<ReturnType<PDFDocument["embedFont"]>>;
  bold: Awaited<ReturnType<PDFDocument["embedFont"]>>;
  ink: ReturnType<typeof rgb>;
  mute: ReturnType<typeof rgb>;
  gold: ReturnType<typeof rgb>;
};

async function embedPdfFonts(pdf: PDFDocument): Promise<PdfFontBundle> {
  return {
    helv: await pdf.embedFont(StandardFonts.Helvetica),
    bold: await pdf.embedFont(StandardFonts.HelveticaBold),
    ink: rgb(0.13, 0.16, 0.22),
    mute: rgb(0.45, 0.49, 0.55),
    gold: rgb(0.72, 0.52, 0.04),
  };
}

const LINE_ROW_HEIGHT = 16;
const LINE_AREA_BOTTOM = 120;

function drawPaginatedLineRows(
  pdf: PDFDocument,
  fonts: PdfFontBundle,
  title: string,
  rows: { label: string; qty: string; amount: string }[],
): void {
  let page = pdf.getPages().at(-1) ?? pdf.addPage([595, 842]);
  let y = 650;
  page.drawText(pdfSafeText(title), { x: 40, y, size: 9, font: fonts.bold, color: fonts.ink });
  y -= 22;

  for (const row of rows) {
    if (y < LINE_AREA_BOTTOM) {
      page = pdf.addPage([595, 842]);
      y = 790;
      page.drawText(pdfSafeText(title), { x: 40, y, size: 9, font: fonts.bold, color: fonts.ink });
      y -= 22;
    }
    page.drawText(pdfSafeText(row.label).slice(0, 48), {
      x: 40,
      y,
      size: 9,
      font: fonts.helv,
      color: fonts.ink,
    });
    page.drawText(pdfSafeText(row.qty), { x: 300, y, size: 9, font: fonts.helv, color: fonts.mute });
    page.drawText(pdfSafeText(row.amount), {
      x: 460,
      y,
      size: 9,
      font: fonts.bold,
      color: fonts.ink,
    });
    y -= LINE_ROW_HEIGHT;
  }
}

function drawInvoiceTotals(
  pdf: PDFDocument,
  fonts: PdfFontBundle,
  totals: { taxable?: string; tax?: string; total: string; footnote: string },
): void {
  const page = pdf.addPage([595, 842]);
  let y = 96;
  if (totals.taxable) {
    page.drawText(pdfSafeText(totals.taxable), { x: 40, y, size: 9, font: fonts.helv, color: fonts.mute });
    y -= 14;
  }
  if (totals.tax) {
    page.drawText(pdfSafeText(totals.tax), { x: 40, y, size: 9, font: fonts.helv, color: fonts.mute });
    y -= 14;
  }
  page.drawText(pdfSafeText(totals.total), { x: 40, y: Math.min(y, 64), size: 12, font: fonts.bold, color: fonts.gold });
  page.drawText(pdfSafeText(totals.footnote), { x: 40, y: 40, size: 7, font: fonts.helv, color: fonts.mute });
}

export async function renderFinalInvoicePdf(
  facts: FinalInvoiceFacts,
): Promise<Uint8Array> {
  const pdf = await PDFDocument.create();
  const fonts = await embedPdfFonts(pdf);
  const page = pdf.addPage([595, 842]);

  page.drawText("OASIS BAKLAWA", { x: 40, y: 790, size: 18, font: fonts.bold, color: fonts.ink });
  page.drawText("Tax Invoice", { x: 40, y: 770, size: 11, font: fonts.helv, color: fonts.mute });
  page.drawText(pdfSafeText(facts.business_name), { x: 40, y: 720, size: 13, font: fonts.bold, color: fonts.ink });
  page.drawText(pdfSafeText(`Invoice: ${facts.invoice_number}`), { x: 40, y: 700, size: 10, font: fonts.helv, color: fonts.ink });
  page.drawText(pdfSafeText(`Order: ${facts.order_number}`), { x: 40, y: 684, size: 10, font: fonts.helv, color: fonts.mute });
  page.drawText(pdfSafeText(`Date: ${fmtDate(facts.invoice_date)}`), { x: 400, y: 790, size: 9, font: fonts.helv, color: fonts.mute });

  drawPaginatedLineRows(
    pdf,
    fonts,
    "LINE ITEMS",
    facts.lines.map((line) => ({
      label: line.description || line.sku || "Item",
      qty: `${line.actual_dispatch_qty} ${line.uom}`,
      amount: fmtINR(line.line_total, facts.currency),
    })),
  );

  drawInvoiceTotals(pdf, fonts, {
    taxable: `Taxable: ${fmtINR(facts.taxable_total, facts.currency)}`,
    tax: `Tax: ${fmtINR(facts.tax_total, facts.currency)}`,
    total: `Total: ${fmtINR(facts.gross_total, facts.currency)}`,
    footnote: "Frozen at issue — quantities from dispatch receipt.",
  });

  const bytes = await pdf.save();
  validateCustomerPdfBytes(bytes);
  return bytes;
}

type SnapshotLine = {
  product_name?: string;
  sku?: string;
  quantity?: number;
  uom?: string;
  line_total?: number;
};

export async function renderProformaInvoicePdf(
  facts: ProformaInvoiceFacts,
): Promise<Uint8Array> {
  const snap = facts.frozen_commercial_snapshot;
  const companyName = typeof snap.company_name === "string"
    ? snap.company_name
    : "Customer";
  const salesOrderValue = Number(snap.sales_order_value ?? 0);
  const currency = typeof snap.currency === "string" ? snap.currency : "INR";
  const lines = Array.isArray(snap.lines) ? snap.lines as SnapshotLine[] : [];

  const pdf = await PDFDocument.create();
  const fonts = await embedPdfFonts(pdf);
  const page = pdf.addPage([595, 842]);

  page.drawText("OASIS BAKLAWA", { x: 40, y: 790, size: 18, font: fonts.bold, color: fonts.ink });
  page.drawText("Proforma Invoice", { x: 40, y: 770, size: 11, font: fonts.helv, color: fonts.mute });
  page.drawText(pdfSafeText(companyName), { x: 40, y: 720, size: 13, font: fonts.bold, color: fonts.ink });
  const piNumber = facts.customer_visible_pi_number ?? "-";
  page.drawText(pdfSafeText(`PI: ${piNumber}`), { x: 40, y: 700, size: 10, font: fonts.helv, color: fonts.ink });
  page.drawText(pdfSafeText(`Order: ${facts.order_number}`), { x: 40, y: 684, size: 10, font: fonts.helv, color: fonts.mute });
  page.drawText(pdfSafeText(`Issued: ${fmtDate(facts.issued_at)}`), { x: 400, y: 790, size: 9, font: fonts.helv, color: fonts.mute });

  drawPaginatedLineRows(
    pdf,
    fonts,
    "COMMERCIAL LINES (FROZEN)",
    lines.map((line) => ({
      label: String(line.product_name || line.sku || "Item"),
      qty: `${line.quantity ?? ""} ${line.uom ?? ""}`.trim(),
      amount: fmtINR(Number(line.line_total ?? 0), currency),
    })),
  );

  drawInvoiceTotals(pdf, fonts, {
    taxable: "",
    tax: "",
    total: `Sales order value: ${fmtINR(salesOrderValue, currency)}`,
    footnote: "Frozen commercial snapshot at issue.",
  });

  const bytes = await pdf.save();
  validateCustomerPdfBytes(bytes);
  return bytes;
}

export type ArtifactRow = {
  document_type: ProducerDocumentType;
  document_id: string;
  company_id: string;
  bucket_id: string;
  object_path: string;
};

export type ProducerStorageAdmin = {
  storage: {
    from: (bucket: string) => {
      upload: (
        path: string,
        body: Uint8Array,
        opts: { contentType: string; upsert: boolean },
      ) => Promise<{ error: { message: string } | null }>;
      download: (path: string) => Promise<{
        data: Blob | null;
        error: { message: string } | null;
      }>;
      remove: (paths: string[]) => Promise<{ error: { message: string } | null }>;
    };
  };
  from: (table: string) => {
    select: (cols: string) => {
      eq: (
        col: string,
        val: string,
      ) => {
        eq: (
          col2: string,
          val2: string,
        ) => {
          maybeSingle: () => Promise<{
            data: ArtifactRow | null;
            error: { message: string; code?: string } | null;
          }>;
        };
      };
    };
    insert: (row: Record<string, unknown>) => Promise<{
      error: { message: string; code?: string } | null;
    }>;
  };
};

function artifactRowMatches(
  row: ArtifactRow,
  args: {
    documentType: ProducerDocumentType;
    documentId: string;
    companyId: string;
    bucket: string;
    objectPath: string;
  },
): boolean {
  return row.document_type === args.documentType &&
    row.company_id === args.companyId &&
    row.bucket_id === args.bucket &&
    row.object_path === args.objectPath;
}

async function fetchArtifactRow(
  admin: ProducerStorageAdmin,
  documentType: ProducerDocumentType,
  documentId: string,
): Promise<ArtifactRow | null> {
  const { data, error } = await admin.from("customer_document_artifacts")
    .select("document_type,document_id,company_id,bucket_id,object_path")
    .eq("document_type", documentType)
    .eq("document_id", documentId).maybeSingle();
  if (error) throw new ProducerError("ARTIFACT_LOOKUP_FAILED", 503);
  return data;
}

async function verifyStoredPdfObject(
  admin: ProducerStorageAdmin,
  bucket: "final-invoices" | "proforma-invoices",
  objectPath: string,
): Promise<void> {
  const { data: downloaded, error: downloadError } = await admin.storage
    .from(bucket).download(objectPath);
  if (downloadError || !downloaded) {
    throw new ProducerError("ARTIFACT_STORAGE_MISSING", 502);
  }
  const verified = new Uint8Array(await downloaded.arrayBuffer());
  validateCustomerPdfBytes(verified);
}

async function insertArtifactRow(
  admin: ProducerStorageAdmin,
  row: {
    document_type: ProducerDocumentType;
    document_id: string;
    company_id: string;
    bucket_id: string;
    object_path: string;
  },
): Promise<{ ok: true } | { ok: false; code?: string }> {
  const { error: insertError } = await admin.from("customer_document_artifacts").insert({
    ...row,
    content_type: "application/pdf",
  });
  if (!insertError) return { ok: true };
  return { ok: false, code: insertError.code };
}

async function returnIdempotentArtifact(
  admin: ProducerStorageAdmin,
  bucket: "final-invoices" | "proforma-invoices",
  objectPath: string,
): Promise<{ ok: true; idempotent: true; object_path: string }> {
  await verifyStoredPdfObject(admin, bucket, objectPath);
  return { ok: true, idempotent: true, object_path: objectPath };
}

async function recoverOrRegisterExistingObject(args: {
  admin: ProducerStorageAdmin;
  bucket: "final-invoices" | "proforma-invoices";
  objectPath: string;
  documentType: ProducerDocumentType;
  documentId: string;
  companyId: string;
}): Promise<{ ok: true; idempotent: boolean; object_path: string }> {
  await verifyStoredPdfObject(args.admin, args.bucket, args.objectPath);
  const inserted = await insertArtifactRow(args.admin, {
    document_type: args.documentType,
    document_id: args.documentId,
    company_id: args.companyId,
    bucket_id: args.bucket,
    object_path: args.objectPath,
  });
  if (inserted.ok) {
    return { ok: true, idempotent: false, object_path: args.objectPath };
  }
  if (inserted.code === "23505") {
    const race = await fetchArtifactRow(args.admin, args.documentType, args.documentId);
    if (race && artifactRowMatches(race, args)) {
      return returnIdempotentArtifact(args.admin, args.bucket, args.objectPath);
    }
  }
  throw new ProducerError("ARTIFACT_REGISTRATION_FAILED", 502);
}

export async function registerCustomerDocumentArtifact(args: {
  admin: ProducerStorageAdmin;
  bucket: "final-invoices" | "proforma-invoices";
  objectPath: string;
  documentType: ProducerDocumentType;
  documentId: string;
  companyId: string;
  pdfBytes: Uint8Array;
}): Promise<{ ok: true; idempotent: boolean; object_path: string }> {
  const lookupArgs = {
    documentType: args.documentType,
    documentId: args.documentId,
    companyId: args.companyId,
    bucket: args.bucket,
    objectPath: args.objectPath,
  };

  const existing = await fetchArtifactRow(
    args.admin,
    args.documentType,
    args.documentId,
  );
  if (existing) {
    if (artifactRowMatches(existing, lookupArgs)) {
      return returnIdempotentArtifact(args.admin, args.bucket, args.objectPath);
    }
    throw new ProducerError("ARTIFACT_CONFLICT", 409);
  }

  const { error: uploadError } = await args.admin.storage.from(args.bucket).upload(
    args.objectPath,
    args.pdfBytes,
    { contentType: "application/pdf", upsert: false },
  );
  if (uploadError) {
    const msg = uploadError.message.toLowerCase();
    if (msg.includes("already exists") || msg.includes("duplicate")) {
      const retry = await fetchArtifactRow(
        args.admin,
        args.documentType,
        args.documentId,
      );
      if (retry && artifactRowMatches(retry, lookupArgs)) {
        return returnIdempotentArtifact(args.admin, args.bucket, args.objectPath);
      }
      return recoverOrRegisterExistingObject(args);
    }
    throw new ProducerError("PDF_UPLOAD_FAILED", 502);
  }

  const { data: downloaded, error: downloadError } = await args.admin.storage
    .from(args.bucket).download(args.objectPath);
  if (downloadError || !downloaded) {
    // Keep the uploaded object so a concurrent recovery path can verify/register it.
    throw new ProducerError("UPLOAD_VERIFICATION_FAILED", 502);
  }
  const verified = new Uint8Array(await downloaded.arrayBuffer());
  validateCustomerPdfBytes(verified);

  const inserted = await insertArtifactRow(args.admin, {
    document_type: args.documentType,
    document_id: args.documentId,
    company_id: args.companyId,
    bucket_id: args.bucket,
    object_path: args.objectPath,
  });

  if (inserted.ok) {
    return { ok: true, idempotent: false, object_path: args.objectPath };
  }

  if (inserted.code === "23505") {
    const race = await fetchArtifactRow(args.admin, args.documentType, args.documentId);
    if (race && artifactRowMatches(race, lookupArgs)) {
      return returnIdempotentArtifact(args.admin, args.bucket, args.objectPath);
    }
  }

  throw new ProducerError("ARTIFACT_REGISTRATION_FAILED", 502);
}