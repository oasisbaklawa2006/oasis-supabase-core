import { assert, assertEquals } from "jsr:@std/assert";
import { decodeJwtRole } from "./adminProvisionUser.ts";
import { trustedServiceRoleAuthorization } from "./trustedServiceRoleAuthorization.ts";

const encodeBase64Url = (value: unknown): string =>
  btoa(JSON.stringify(value)).replace(/\+/g, "-").replace(/\//g, "_").replace(
    /=+$/,
    "",
  );

const serviceRoleJwt = `${encodeBase64Url({ alg: "HS256" })}.${
  encodeBase64Url({ role: "service_role", iss: "supabase" })
}.signature`;

Deno.test("decodeJwtRole returns service_role from a gateway-verified-shaped JWT", () => {
  assertEquals(decodeJwtRole(serviceRoleJwt), "service_role");
});

Deno.test("trustedServiceRoleAuthorization accepts secret and service_role JWT paths", () => {
  const secret = "sb_secret_test_forwarder_value";
  assert(trustedServiceRoleAuthorization(`Bearer ${secret}`, secret));
  assert(trustedServiceRoleAuthorization(`Bearer ${serviceRoleJwt}`));
  assert(
    trustedServiceRoleAuthorization(`Bearer ${serviceRoleJwt}`, secret),
  );
  assert(
    !trustedServiceRoleAuthorization(
      `Bearer ${encodeBase64Url({ alg: "HS256" })}.${
        encodeBase64Url({ role: "authenticated" })
      }.sig`,
    ),
  );
});
