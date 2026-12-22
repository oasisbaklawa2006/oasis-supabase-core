import { serve } from "https://deno.land/std@0.224.0/http/server.ts";
import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2.49.10";
import {
  assertIssuedFinalInvoice,
  assertIssuedProformaInvoice,
  bucketForDocumentType,
  customerDocumentObjectPath,
  type FinalInvoiceFacts,
  normalizeProducerUuid,
  parseProducerRequestBody,
  type ProducerDocumentType,
  type ProducerStorageAdmin,
  ProducerError,
  type ProformaInvoiceFacts,
  registerCustomerDocumentArtifact,
  renderFinalInvoicePdf,
  renderProformaInvoicePdf,
} from "../_shared/customerDocumentArtifactProducer.ts";
import { trustedServiceRoleAuthorization } from "../_shared/trustedServiceRoleAuthorization.ts";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Content-Type": "application/json",
};

const json = (status: number, body: Record<string, unknown>) =>
  new Response(JSON.stringify(body), { status, headers: cors });

export async function loadFinalInvoiceFacts(
  admin: SupabaseClient,
  documentId: string,
): Promise<FinalInvoiceFacts> {
  const { data: invoice, error } = await admin.from("final_invoices").select(
    "id, company_id, invoice_number, invoice_date, currency, taxable_total, tax_total, gross_total, status, order_id",
  ).eq("id", documentId).maybeSingle();
  if (error || !invoice) {
    throw new ProducerError("DOCUMENT_NOT_FOUND", 404);
  }

  const { data: order, error: orderError } = await admin.from("orders")
    .select("order_number").eq("id", invoice.order_id).maybeSingle();
  if (orderError || !order) {
    throw new ProducerError("DOCUMENT_NOT_FOUND", 404);
  }

  const { data: company, error: companyError } = await admin.from("companies")
    .select("business_name").eq("id", invoice.company_id).maybeSingle();
  if (companyError || !company) {
    throw new ProducerError("DOCUMENT_NOT_FOUND", 404);
  }

  const { data: lines, error: linesError } = await admin.from("final_invoice_lines")
    .select("description, sku, actual_dispatch_qty, uom, unit_price, line_total")
    .eq("final_invoice_id", documentId)
    .order("created_at", { ascending: true });
  if (linesError) {
    throw new ProducerError("DOCUMENT_NOT_FOUND", 404);
  }

  return {
    id: normalizeProducerUuid(invoice.id),
    company_id: normalizeProducerUuid(invoice.company_id),
    invoice_number: invoice.invoice_number,
    invoice_date: invoice.invoice_date,
    currency: invoice.currency,
    taxable_total: Number(invoice.taxable_total),
    tax_total: Number(invoice.tax_total),
    gross_total: Number(invoice.gross_total),
    status: invoice.status,
    business_name: company.business_name,
    order_number: order.order_number,
    lines: (lines ?? []).map((line) => ({
      description: line.description,
      sku: line.sku,
      actual_dispatch_qty: Number(line.actual_dispatch_qty),
      uom: line.uom,
      unit_price: Number(line.unit_price),
      line_total: Number(line.line_total),
    })),
  };
}

export async function loadProformaInvoiceFacts(
  admin: SupabaseClient,
  documentId: string,
): Promise<ProformaInvoiceFacts> {
  const { data: pi, error } = await admin.from("sales_order_proforma_invoices")
    .select(
      "id, status, customer_visible_pi_number, issued_at, frozen_commercial_snapshot, order_id",
    ).eq("id", documentId).maybeSingle();
  if (error || !pi) {
    throw new ProducerError("DOCUMENT_NOT_FOUND", 404);
  }

  const { data: order, error: orderError } = await admin.from("orders")
  .select("order_number, company_id").eq("id", pi.order_id).maybeSingle();
  if (orderError || !order) {
    throw new ProducerError("DOCUMENT_NOT_FOUND", 404);
  }

  const snap = pi.frozen_commercial_snapshot as Record<string, unknown>;
  const snapCompany = typeof snap.company_id === "string" ? snap.company_id : order.company_id;

  return {
    id: normalizeProducerUuid(pi.id),
    company_id: normalizeProducerUuid(snapCompany),
    customer_visible_pi_number: pi.customer_visible_pi_number,
    issued_at: pi.issued_at,
    status: pi.status,
    order_number: order.order_number,
    frozen_commercial_snapshot: snap,
  };
}

export async function processCustomerDocumentArtifactRequest(
  req: Request,
  deps: {
    createAdmin?: (url: string, key: string) => SupabaseClient;
    serviceRoleKey?: string;
    supabaseUrl?: string;
  } = {},
): Promise<Response> {
  if (req.method === "OPTIONS") return new Response(null, { headers: cors });
  if (req.method !== "POST") {
    return json(405, { ok: false, error: "METHOD_NOT_ALLOWED" });
  }

  const serviceRoleKey = deps.serviceRoleKey ??
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  const authorization = req.headers.get("Authorization") ?? "";
  if (!serviceRoleKey || !trustedServiceRoleAuthorization(authorization)) {
    return json(401, { ok: false, error: "TRUSTED_PROCESSOR_REQUIRED" });
  }

  const supabaseUrl = deps.supabaseUrl ?? Deno.env.get("SUPABASE_URL");
  if (!supabaseUrl) {
    return json(503, { ok: false, error: "PRODUCER_NOT_CONFIGURED" });
  }

  const createAdmin = deps.createAdmin ??
    ((url: string, key: string) =>
      createClient(url, key, {
        auth: { persistSession: false, autoRefreshToken: false },
      }));

  let body: { document_id: string; document_type: ProducerDocumentType };
  try {
    body = parseProducerRequestBody(await req.json());
  } catch (error) {
    if (error instanceof ProducerError) {
      return json(error.status, { ok: false, error: error.code });
    }
    return json(400, { ok: false, error: "INVALID_REQUEST" });
  }

  const admin = createAdmin(supabaseUrl, serviceRoleKey);

  try {
    const bucket = bucketForDocumentType(body.document_type);
    let companyId: string;
    let pdfBytes: Uint8Array;

    if (body.document_type === "FINAL_INVOICE") {
      const facts = await loadFinalInvoiceFacts(admin, body.document_id);
      assertIssuedFinalInvoice(facts);
      if (facts.id !== body.document_id) {
        throw new ProducerError("DOCUMENT_NOT_FOUND", 404);
      }
      companyId = facts.company_id;
      pdfBytes = await renderFinalInvoicePdf(facts);
    } else {
      const facts = await loadProformaInvoiceFacts(admin, body.document_id);
      assertIssuedProformaInvoice(facts);
      companyId = facts.company_id;
      pdfBytes = await renderProformaInvoicePdf(facts);
    }

    const objectPath = customerDocumentObjectPath(companyId, body.document_id);
    if (objectPath.includes("..") || objectPath.includes("//")) {
      throw new ProducerError("INVALID_OBJECT_PATH", 500);
    }

    const result = await registerCustomerDocumentArtifact({
      admin: admin as unknown as ProducerStorageAdmin,
      bucket,
      objectPath,
      documentType: body.document_type,
      documentId: body.document_id,
      companyId,
      pdfBytes,
    });

    return json(200, {
      ok: true,
      document_type: body.document_type,
      document_id: body.document_id,
      bucket,
      object_path: result.object_path,
      idempotent: result.idempotent,
      bytes: pdfBytes.byteLength,
    });
  } catch (error) {
    if (error instanceof ProducerError) {
      return json(error.status, { ok: false, error: error.code });
    }
    console.error(
      "[customer-document-artifacts-producer]",
      error instanceof Error ? error.message : "unknown",
    );
    return json(500, { ok: false, error: "INTERNAL_ERROR" });
  }
}

if (import.meta.main) {
  serve((req) => processCustomerDocumentArtifactRequest(req));
}