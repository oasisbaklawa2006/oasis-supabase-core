// RETIRED (C-01). This endpoint let anonymous callers probe, with the service
// role, whether an email or a phone fragment belonged to an account.
// Buyer pre-auth eligibility is served by buyer-login-gateway.
export function handleRequest(_req: Request): Response {
  return new Response(JSON.stringify({ error: "gone", retired: true }), {
    status: 410,
    headers: { "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}

if (import.meta.main) Deno.serve(handleRequest);
