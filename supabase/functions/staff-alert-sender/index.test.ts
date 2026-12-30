import { assertEquals } from "jsr:@std/assert@1";
import {
  alertPayload,
  handleStaffAlertRequest,
  type StaffAlert,
} from "./index.ts";

const alert = (
  n: number,
  kind: StaffAlert["kind"] = "new_message",
): StaffAlert => ({
  alert_id: `a${n}`,
  lease_token: `l${n}`,
  kind,
  phone_e164: "+919000000001",
  customer_label: "Test\ncustomer",
  message_at: "2026-12-28T13:45:00Z",
});

function setup(alerts: StaffAlert[], enabled = "true", recordOk = true) {
  const calls: { name: string; args?: Record<string, unknown> }[] = [];
  const admin = {
    rpc(name: string, args?: Record<string, unknown>) {
      calls.push({ name, args });
      const data = name.startsWith("verify")
        ? args?._candidate === "good"
        : name.startsWith("claim")
        ? alerts
        : name.startsWith("complete")
        ? recordOk
        : 0;
      return Promise.resolve({ data, error: null });
    },
  };
  const env = (name: string) =>
    ({ STAFF_ALERTS_ENABLED: enabled, CLICK2API_API_KEY: "test-key" })[name];
  const run = async (response: () => Response, secret = "good") => {
    let sends = 0;
    const result = await handleStaffAlertRequest(
      new Request("http://x", {
        method: "POST",
        headers: { "x-oasis-worker-secret": secret },
      }),
      // deno-lint-ignore no-explicit-any
      admin as any,
      env,
      () => {
        sends += 1;
        return Promise.resolve(response());
      },
    );
    const outcomes = calls.filter((c) => c.name === "complete_staff_alert_v1")
      .map((c) => c.args?.p_outcome);
    return {
      status: result.status,
      body: await result.json(),
      sends,
      outcomes,
    };
  };
  return { run, calls };
}

const accepted = () => Response.json({ messages: [{ id: "wamid.1" }] });

Deno.test("templates carry the customer, then IST time or minutes waited", () => {
  const fresh =
    alertPayload(alert(1), new Date("2026-12-28T14:05:00Z")).template;
  assertEquals(fresh.name, "staff_new_message");
  const [who, when] = fresh.components[0].parameters.map((p) => p.text);
  assertEquals(who, "Test customer");
  assertEquals(/28 Dec.*7:15/.test(when), true);
  const late =
    alertPayload(alert(1, "unclaimed"), new Date("2026-12-28T14:05:00Z"))
      .template;
  assertEquals(late.name, "staff_unclaimed_message");
  assertEquals(late.components[0].parameters[1].text, "20");
  const order =
    alertPayload({ ...alert(1), kind: "new_order" }, new Date()).template;
  assertEquals(order.name, "staff_new_order");
});

Deno.test("a wrong secret claims and sends nothing", async () => {
  const { run, calls } = setup([alert(1)]);
  const result = await run(accepted, "bad");
  assertEquals([result.status, result.sends, calls.length], [403, 0, 1]);
});

Deno.test("switched off: nothing is claimed or sent", async () => {
  const { run, calls } = setup([alert(1)], "false");
  const result = await run(accepted);
  assertEquals(
    [result.status, result.body.enabled, result.sends, calls.length],
    [200, false, 0, 1],
  );
});

Deno.test("accepted sends are recorded as sent", async () => {
  const result = await setup([alert(1), alert(2)]).run(accepted);
  assertEquals([result.status, result.sends, result.outcomes], [200, 2, [
    "sent",
    "sent",
  ]]);
});

Deno.test("a server error is unknown, and the rest of the batch is handed back", async () => {
  const result = await setup([alert(1), alert(2)]).run(() =>
    new Response("", { status: 500 })
  );
  assertEquals([result.status, result.sends, result.outcomes], [502, 1, [
    "unknown",
    "retry",
  ]]);
});

Deno.test("a rejected template fails that alert and continues", async () => {
  const result = await setup([alert(1), alert(2)]).run(() =>
    new Response("", { status: 400 })
  );
  assertEquals([result.sends, result.outcomes], [2, ["failed", "failed"]]);
});

Deno.test("a rejected credential retries later and stops", async () => {
  const result = await setup([alert(1), alert(2)]).run(() =>
    new Response("", { status: 401 })
  );
  assertEquals([result.sends, result.outcomes], [1, ["retry", "retry"]]);
});

Deno.test("2xx without a message id is unknown", async () => {
  const result = await setup([alert(1)]).run(() => Response.json({}));
  assertEquals(result.outcomes, ["unknown"]);
});

Deno.test("an outcome that cannot be recorded stops further sends", async () => {
  const result = await setup([alert(1), alert(2)], "true", false).run(accepted);
  assertEquals([result.status, result.sends], [502, 1]);
});
