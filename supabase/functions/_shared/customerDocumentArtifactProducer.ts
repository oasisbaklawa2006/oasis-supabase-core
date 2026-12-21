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
  return { document_id, document_type };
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
  return `${companyId}/${documentId}.pdf`;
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

export async function renderFinalInvoicePdf(
  facts: FinalInvoiceFacts,
): Promise<Uint8Array> {
  const pdf = await PDFDocument.create();
  const page = pdf.addPage([595, 842]);
  const helv = await pdf.embedFont(StandardFonts.Helvetica);
  const bold = await pdf.embedFont(StandardFonts.HelveticaBold);
  const ink = rgb(0.13, 0.16, 0.22);
  const mute = rgb(0.45, 0.49, 0.55);
  const gold = rgb(0.72, 0.52, 0.04);

  page.drawText("OASIS BAKLAWA", { x: 40, y: 790, size: 18, font: bold, color: ink });
  page.drawText("Tax Invoice", { x: 40, y: 770, size: 11, font: helv, color: mute });
  page.drawText(facts.business_name, { x: 40, y: 720, size: 13, font: bold, color: ink });
  page.drawText(`Invoice: ${facts.invoice_number}`, { x: 40, y: 700, size: 10, font: helv, color: ink });
  page.drawText(`Order: ${facts.order_number}`, { x: 40, y: 684, size: 10, font: helv, color: mute });
  page.drawText(`Date: ${fmtDate(facts.invoice_date)}`, { x: 400, y: 790, size: 9, font: helv, color: mute });

  let y = 650;
  page.drawText("LINE ITEMS", { x: 40, y, size: 9, font: bold, color: ink });
  y -= 22;
  for (const line of facts.lines) {
    if (y < 120) break;
    const label = line.description || line.sku || "Item";
    page.drawText(label.slice(0, 48), { x: 40, y, size: 9, font: helv, color: ink });
    page.drawText(
      `${line.actual_dispatch_qty} ${line.uom}`,
      { x: 300, y, size: 9, font: helv, color: mute },
    );
    page.drawText(
      fmtINR(line.line_total, facts.currency),
      { x: 460, y, size: 9, font: bold, color: ink },
    );
    y -= 16;
  }

  page.drawText(
    `Taxable: ${fmtINR(facts.taxable_total, facts.currency)}`,
    { x: 40, y: 96, size: 9, font: helv, color: mute },
  );
  page.drawText(
    `Tax: ${fmtINR(facts.tax_total, facts.currency)}`,
    { x: 40, y: 82, size: 9, font: helv, color: mute },
  );
  page.drawText(
    `Total: ${fmtINR(facts.gross_total, facts.currency)}`,
    { x: 40, y: 64, size: 12, font: bold, color: gold },
  );
  page.drawText("Frozen at issue — quantities from dispatch receipt.", {
    x: 40,
    y: 40,
    size: 7,
    font: helv,
    color: mute,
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
  const page = pdf.addPage([595, 842]);
  const helv = await pdf.embedFont(StandardFonts.Helvetica);
  const bold = await pdf.embedFont(StandardFonts.HelveticaBold);
  const ink = rgb(0.13, 0.16, 0.22);
  const mute = rgb(0.45, 0.49, 0.55);
  const gold = rgb(0.72, 0.52, 0.04);

  page.drawText("OASIS BAKLAWA", { x: 40, y: 790, size: 18, font: bold, color: ink });
  page.drawText("Proforma Invoice", { x: 40, y: 770, size: 11, font: helv, color: mute });
  page.drawText(companyName, { x: 40, y: 720, size: 13, font: bold, color: ink });
  const piNumber = facts.customer_visible_pi_number ?? "—";
  page.drawText(`PI: ${piNumber}`, { x: 40, y: 700, size: 10, font: helv, color: ink });
  page.drawText(`Order: ${facts.order_number}`, { x: 40, y: 684, size: 10, font: helv, color: mute });
  page.drawText(`Issued: ${fmtDate(facts.issued_at)}`, { x: 400, y: 790, size: 9, font: helv, color: mute });

  let y = 650;
  page.drawText("COMMERCIAL LINES (FROZEN)", { x: 40, y, size: 9, font: bold, color: ink });
  y -= 22;
  for (const line of lines) {
    if (y < 120) break;
    const label = line.product_name || line.sku || "Item";
    page.drawText(String(label).slice(0, 48), { x: 40, y, size: 9, font: helv, color: ink });
    page.drawText(
      `${line.quantity ?? ""} ${line.uom ?? ""}`.trim(),
      { x: 300, y, size: 9, font: helv, color: mute },
    );
    page.drawText(
      fmtINR(Number(line.line_total ?? 0), currency),
      { x: 460, y, size: 9, font: bold, color: ink },
    );
    y -= 16;
  }

  page.drawText(
    `Sales order value: ${fmtINR(salesOrderValue, currency)}`,
    { x: 40, y: 64, size: 12, font: bold, color: gold },
  );
  page.drawText("Frozen commercial snapshot at issue.", {
    x: 40,
    y: 40,
    size: 7,
    font: helv,
    color: mute,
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

export async function registerCustomerDocumentArtifact(args: {
  admin: ProducerStorageAdmin;
  bucket: "final-invoices" | "proforma-invoices";
  objectPath: string;
  documentType: ProducerDocumentType;
  documentId: string;
  companyId: string;
  pdfBytes: Uint8Array;
}): Promise<{ ok: true; idempotent: boolean; object_path: string }> {
  const existing = await args.admin.from("customer_document_artifacts")
    .select("document_type,document_id,company_id,bucket_id,object_path")
    .eq("document_type", args.documentType)
    .eq("document_id", args.documentId).maybeSingle();
  if (existing.error) {
    throw new ProducerError("ARTIFACT_LOOKUP_FAILED", 503);
  }
  if (existing.data) {
    if (
      existing.data.document_type === args.documentType &&
      existing.data.company_id === args.companyId &&
      existing.data.bucket_id === args.bucket &&
      existing.data.object_path === args.objectPath
    ) {
      return { ok: true, idempotent: true, object_path: args.objectPath };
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
      const retry = await args.admin.from("customer_document_artifacts")
        .select("document_type,document_id,company_id,bucket_id,object_path")
        .eq("document_type", args.documentType)
        .eq("document_id", args.documentId).maybeSingle();
      if (
        retry.data?.object_path === args.objectPath &&
        retry.data.document_type === args.documentType
      ) {
        return { ok: true, idempotent: true, object_path: args.objectPath };
      }
      throw new ProducerError("STORAGE_OBJECT_EXISTS_UNREGISTERED", 409);
    }
    throw new ProducerError("PDF_UPLOAD_FAILED", 502);
  }

  const { data: downloaded, error: downloadError } = await args.admin.storage
    .from(args.bucket).download(args.objectPath);
  if (downloadError || !downloaded) {
    await args.admin.storage.from(args.bucket).remove([args.objectPath]);
    throw new ProducerError("UPLOAD_VERIFICATION_FAILED", 502);
  }
  const verified = new Uint8Array(await downloaded.arrayBuffer());
  validateCustomerPdfBytes(verified);

  const { error: insertError } = await args.admin.from(
    "customer_document_artifacts",
  ).insert({
    document_type: args.documentType,
    document_id: args.documentId,
    company_id: args.companyId,
    bucket_id: args.bucket,
    object_path: args.objectPath,
    content_type: "application/pdf",
  });

  if (insertError) {
    if (insertError.code === "23505") {
      const race = await args.admin.from("customer_document_artifacts")
        .select("document_type,document_id,company_id,bucket_id,object_path")
        .eq("document_type", args.documentType)
        .eq("document_id", args.documentId).maybeSingle();
      if (
        race.data?.object_path === args.objectPath &&
        race.data.document_type === args.documentType
      ) {
        return { ok: true, idempotent: true, object_path: args.objectPath };
      }
    }
    await args.admin.storage.from(args.bucket).remove([args.objectPath]);
    throw new ProducerError("ARTIFACT_REGISTRATION_FAILED", 502);
  }

  return { ok: true, idempotent: false, object_path: args.objectPath };
}