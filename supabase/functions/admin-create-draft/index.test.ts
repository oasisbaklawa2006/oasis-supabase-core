import { assert, assertEquals } from "jsr:@std/assert@1.0.10";

const source = await Deno.readTextFile(
  new URL("./index.ts", import.meta.url),
);

Deno.test("legacy admin draft source retains access control and order creation", () => {
  assert(source.includes("supabaseAdmin.auth.getUser(token)"));
  assert(source.includes('["ADMIN", "SUPER_ADMIN"]'));
  assert(source.includes("const orderStatus"));
  assert(source.includes("order_id: orderId"));
  assert(source.includes("admin_create_parser_order_draft_atomic_v1"));
  assert(source.includes("company_id: resolvedCompanyId"));
});

Deno.test("admin-create-draft cannot send to a request-selected WhatsApp recipient", () => {
  assert(!source.includes("/functions/v1/send-whatsapp"));
  assert(!source.includes("fetch(waUrl"));
  assert(
    !source.includes(
      'Authorization: `Bearer ${Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")}`',
    ),
  );
  assert(!source.includes("console.log(whatsapp_message"));
});

Deno.test("optional notification input is explicitly reported as not sent", () => {
  assert(source.includes("send_whatsapp_to || whatsapp_message"));
  assert(!source.includes("send_whatsapp_to && whatsapp_message"));
  assert(source.includes('"NOT_SENT_RELEASE_GATED"'));
  assert(source.includes('"NOT_REQUESTED"'));
  assert(
    source.includes("whatsapp_notification_status: whatsappNotificationStatus"),
  );
  assertEquals(source.includes("whatsapp_notification_status: true"), false);
  const rpcCall = source.indexOf(
    "admin_create_parser_order_draft_atomic_v1",
    source.indexOf("const orderStatus"),
  );
  const rpcArgsEnd = source.indexOf("});", rpcCall);
  assert(rpcCall >= 0 && rpcArgsEnd > rpcCall);
  assert(
    !source.slice(rpcCall, rpcArgsEnd).includes("whatsapp_notification_status"),
  );
});

Deno.test("draft creation retains wamid order dedup but does not conflate it with send dedup", () => {
  assert(source.includes("admin_create_parser_order_draft_atomic_v1"));
  assert(source.includes('deduped: "wamid"'));
  assert(!source.includes("sendViaClick2API"));
});

Deno.test("WAMID replay returns before any company write", () => {
  const lookup = source.indexOf("error: wamidLookupError");
  const failure = source.indexOf("if (wamidLookupError)", lookup);
  const replay = source.indexOf("if (existingByWamid?.id)", failure);
  const companyInsert = source.indexOf(".insert({");
  const companyUpdate = source.indexOf(".update(updatePayload)");
  assert(lookup >= 0 && failure > lookup && replay > failure);
  assert(companyInsert > replay && companyUpdate > replay);
  assert(source.slice(failure, replay).includes("status: 503"));
});

Deno.test("atomic draft RPC failure cannot continue to order creation", () => {
  const rpcCall = source.indexOf(
    "admin_create_parser_order_draft_atomic_v1",
    source.indexOf("const orderStatus"),
  );
  const failure = source.indexOf('"WAMID_LOOKUP_UNAVAILABLE"', rpcCall);
  const webhookStep = source.indexOf("STEP 5: Mark webhooks", failure);
  assert(rpcCall >= 0 && failure > rpcCall);
  assert(webhookStep > failure);
  const errorSlice = source.slice(rpcCall, webhookStep);
  assert(errorSlice.includes("WAMID_LOOKUP_UNAVAILABLE"));
  assert(errorSlice.includes("status === 503"));
  assert(!errorSlice.includes("debug_webhooks"));
});

Deno.test("duplicate WAMID response reports that no WhatsApp was sent", () => {
  const start = source.indexOf('deduped: "wamid"');
  const end = source.indexOf("}), { status: 200", start);
  assert(start >= 0 && end > start);
  assert(
    source.slice(start, end).includes(
      "whatsapp_notification_status: send_whatsapp_to || whatsapp_message",
    ),
  );
  assert(source.slice(start, end).includes('"NOT_SENT_RELEASE_GATED"'));
});
