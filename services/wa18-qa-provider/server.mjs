import { createServer } from "node:http";
import { Readable } from "node:stream";
import { pathToFileURL } from "node:url";
import { readConfig, createQaHandler } from "./service.mjs";

const MAX_BODY = 65536;
const allowedPaths = new Set(["/wa18/ingest", "/wa18/readback"]);
function reject(res, status, error) {
  res.writeHead(status, {"content-type":"application/json","cache-control":"no-store","connection":"close"});
  res.end(JSON.stringify({error}));
}

export function createHttpServer(config, handler = createQaHandler(config)) {
  const host = new URL(config.origin).host;
  const server = createServer({ maxHeaderSize: 8192, requestTimeout: 15000, headersTimeout: 10000 }, async (req,res) => {
    try {
      // TLS must terminate at the dedicated ingress. Never trust forwarded host/scheme.
      if (req.headers.host !== host || !allowedPaths.has(req.url)) return reject(res,404,"not_found");
      if (req.method !== "POST") return reject(res,405,"method_not_allowed");
      const signatureHeaders = req.rawHeaders.filter((_, i) => i % 2 === 0).filter(h => h.toLowerCase()==="x-oasis-signature");
      if (signatureHeaders.length !== 1) return reject(res,401,"invalid_signature");
      if (req.headers["content-encoding"] && req.headers["content-encoding"] !== "identity") return reject(res,415,"unsupported_content_encoding");
      const length = req.headers["content-length"];
      if (length !== undefined && (!/^\d+$/.test(length) || Number(length)>MAX_BODY)) return reject(res,413,"body_too_large");
      // Keep raw bytes, cap memory, and apply an absolute body-read deadline.
      const chunks = [];
      let size=0;
      const timer = setTimeout(() => req.destroy(), 10000);
      try {
        for await (const chunk of req) {
          size += chunk.length;
          if (size>MAX_BODY) { reject(res,413,"body_too_large"); return; }
          chunks.push(chunk);
        }
      } finally { clearTimeout(timer); }
      const request = new Request(config.origin + req.url, {method:"POST", headers:req.headers, body:Buffer.concat(chunks,size)});
      const response = await handler(request);
      if (res.destroyed) return;
      res.writeHead(response.status, Object.fromEntries(response.headers));
      if (response.body) Readable.fromWeb(response.body).pipe(res); else res.end();
    } catch { if (!res.headersSent && !res.destroyed) reject(res,503,"provider_unavailable"); else res.destroy(); }
  });
  server.keepAliveTimeout=5000;
  server.maxRequestsPerSocket=100;
  server.setTimeout(20000, socket => socket.destroy());
  return server;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    const config=readConfig(process.env);
    const server=createHttpServer(config);
    // Container ingress must be private; public plain HTTP is not supported.
    server.listen(config.port,"0.0.0.0",()=>console.log("WA18 QA provider listening behind required TLS ingress"));
    server.on("error",()=>{console.error("WA18_PROVIDER_LISTENER_FAILED");process.exitCode=1;});
    for (const signal of ["SIGTERM","SIGINT"]) process.once(signal,()=>server.close(()=>process.exit(0)));
  } catch { console.error("WA18_PROVIDER_STARTUP_DENIED");process.exitCode=1; }
}
