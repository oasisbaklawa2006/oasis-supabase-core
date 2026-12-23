import { resolveApprovedBuyer, resolverErrorStatus } from "./msg91EmailBuyer.ts";

const EMAIL = "buyer@example.com";
const app = { user_id: "u1", resolved_company_id: "c1", contact_email: EMAIL };

function fakeAdmin(options: { apps?: unknown[]; users?: unknown[]; account?: unknown; authEmail?: string; authError?: { status: number } }) {
  const table = (name: string) => {
    const rows = name === "b2b_applications" ? options.apps ?? [app] : options.users ?? [];
    const query: Record<string, unknown> = {};
    for (const method of ["select", "eq", "ilike", "order"]) query[method] = () => query;
    query.range = () => Promise.resolve({ data: rows, error: null });
    query.maybeSingle = () => Promise.resolve({ data: options.account ?? null, error: null });
    return query;
  };
  const getUserById = () => {
    const user = options.authError ? null : { email: options.authEmail ?? EMAIL };
    return Promise.resolve({ data: { user }, error: options.authError ?? null });
  };
  const fake = { from: table, auth: { admin: { getUserById } } };
  return fake as unknown as Parameters<typeof resolveApprovedBuyer>[0];
}

async function expectResult(options: Parameters<typeof fakeAdmin>[0], expected: string) {
  const result = await resolveApprovedBuyer(fakeAdmin(options), EMAIL);
  const actual = "error" in result ? result.error : result.userId;
  if (actual !== expected) throw new Error(`expected ${expected}, got ${actual}`);
}

Deno.test("a bound account is used only when its Auth email is the verified one", async () => {
  await expectResult({}, "u1");
  await expectResult({ authEmail: "other@example.com" }, "auth_email_mismatch_conflict");
});

Deno.test("an unbound account with a different Auth email is refused", async () => {
  await expectResult({
    apps: [{ ...app, user_id: null }],
    users: [{ id: "u2", email: EMAIL, role: "BUYER", is_active: true }],
    authEmail: "other@example.com",
  }, "auth_email_mismatch_conflict");
});

Deno.test("inactive and employee accounts are refused on both paths", async () => {
  await expectResult({ account: { role: "BUYER", is_active: false } }, "inactive_identity");
  await expectResult({ account: { role: "ADMIN", is_active: true } }, "employee_identity_conflict");
  await expectResult({
    apps: [{ ...app, user_id: null }],
    users: [{ id: "u2", email: EMAIL, role: "BUYER", is_active: false }],
  }, "inactive_identity");
});

Deno.test("a single application without a company is incomplete, not ambiguous", async () => {
  await expectResult({ apps: [{ ...app, resolved_company_id: null }] }, "approved_application_incomplete");
});

Deno.test("an Auth outage is a server fault, not a missing account", async () => {
  await expectResult({ authError: { status: 500 } }, "identity_lookup_failed");
  await expectResult({ authError: { status: 404 } }, "bound_auth_identity_missing");
  await expectResult({
    apps: [{ ...app, user_id: null }],
    users: [{ id: "u2", email: EMAIL, role: "BUYER", is_active: true }],
    authError: { status: 500 },
  }, "identity_lookup_failed");
});

Deno.test("server failures are not reported as access denials", () => {
  if (resolverErrorStatus("identity_lookup_failed") !== 500) throw new Error("expected 500");
  if (resolverErrorStatus("inactive_identity") !== 403) throw new Error("expected 403");
});
