import test from "node:test";
import assert from "node:assert/strict";
import { createHash,createHmac } from "node:crypto";
import { once } from "node:events";
import { request } from "node:http";
import { readConfig,createQaRpcClient,createQaHandler,QA_REF } from "./service.mjs";
import { createHttpServer } from "./server.mjs";

const origin="https://qa-provider.example.invalid";
const secret="offline-only-fixture-not-a-real-secret-1234";
const jwt=ref=>["e30",Buffer.from(JSON.stringify({ref,role:"service_role"})).toString("base64url"),"fixture"].join(".");
const env={WA18_PROVIDER_MODE:"qa",WA18_PROVIDER_ENABLED:"true",WA18_QA_SUPABASE_URL:"https://"+QA_REF+".supabase.co",
 WA18_QA_SERVICE_ROLE_JWT:jwt(QA_REF),CENTRAL_SCAN_SHARED_SECRET:secret,CENTRAL_SCAN_ALLOWED_ORIGIN:origin,
 CENTRAL_SCAN_INGEST_URL:origin+"/wa18/ingest",CENTRAL_SCAN_READBACK_URL:origin+"/wa18/readback"};
const config=readConfig(env);
const order="a8200000-0000-4000-8000-000000000001";
const key="barcode_app|dispatch_gate|CTN-SO-2099-999901|"+order;
const payload={barcode_value:"CTN-SO-2099-999901",contract_version:"1.0",entity_type:"order",expected_barcode:"CTN-SO-2099-999901",order_id:order,order_number:"SO-2099-999901",scan_source:"barcode_app_gate_scan",scan_type:"dispatch_gate",source_app:"barcode_app",verification_status:"verified",verification_type:"gate_check"};
const raw=JSON.stringify({idempotency_key:key,payload});
const digest=s=>createHash("sha256").update(s).digest("hex");
const mac=s=>createHmac("sha256",secret).update(s).digest("hex");
const reply=(data,status=200)=>new Response(JSON.stringify(data),{status});
const read=JSON.stringify({action:"readback",idempotency_key:key});
const requestFor=(path,body,signature=mac(path==="/wa18/readback"?"POST\n"+path+"\n"+body:body))=>new Request(origin+path,{method:"POST",headers:{"content-type":"application/json","x-oasis-signature":signature},body});

test("startup fails closed for disabled, production, cross-project credentials and mismatched paths",()=>{
 for(const patch of [{WA18_PROVIDER_ENABLED:"false"},{WA18_PROVIDER_MODE:"production"},{WA18_QA_SUPABASE_URL:"https://tcxvcatsqqertcnycuop.supabase.co"},{WA18_QA_SERVICE_ROLE_JWT:jwt("tcxvcatsqqertcnycuop")},{CENTRAL_SCAN_READBACK_URL:origin+"/other"},{CENTRAL_SCAN_ALLOWED_ORIGIN:"http://localhost"},{CENTRAL_SCAN_SHARED_SECRET:"short"},{PORT:"0"}]) assert.throws(()=>readConfig({...env,...patch}),/CONFIGURATION_INVALID/);
});
test("RPC client pins exact URL, allowed RPCs and no redirects",async()=>{
 let called=0;
 const client=createQaRpcClient(config,async(url,options)=>{
  called++;assert.equal(url,"https://"+QA_REF+".supabase.co/rest/v1/rpc/wa18_provider_readback_v1");
  assert.equal(options.redirect,"error");assert.equal(options.headers.authorization,"Bearer "+config.key);
  assert.deepEqual(JSON.parse(options.body),{p_key:key});return reply({kind:"missing"});
 });
 assert.deepEqual(await client.rpc("wa18_provider_readback_v1",{p_key:key}),{data:{kind:"missing"},error:null});
 await assert.rejects(client.rpc("other",{}));assert.equal(called,1);
});
test("signed ingest, duplicate, independent readback and conflict preserve committed receipt",async()=>{
 let receipt;let effects=0;let calls=0;
 const handler=createQaHandler(config,async(url,opts)=>{
  calls++;const args=JSON.parse(opts.body);
  if(url.endsWith("/wa18_provider_readback_v1")) return reply(receipt?{kind:"committed",receipt}:{kind:"missing"});
  assert.ok(url.endsWith("/wa18_provider_commit_v1"));assert.equal(args.p_ingest_sha256,digest(args.p_raw));
  if(receipt&&receipt.ingest_sha256!==args.p_ingest_sha256)return reply({code:"23505"},409);
  if(!receipt){effects++;receipt={idempotency_key:key,central_reference:"a8300000-0000-4000-8000-000000000001",submitted_at:"2026-12-12T00:00:00.123456Z",ingest_sha256:args.p_ingest_sha256};}
  return reply({kind:"committed",receipt});
 });
 assert.equal((await handler(requestFor("/wa18/readback",read))).status,404);
 assert.equal((await handler(requestFor("/wa18/ingest",raw,"0".repeat(64)))).status,401);
 const first=await handler(requestFor("/wa18/ingest",raw));const body=await first.text();
 assert.equal(first.status,200);assert.equal(first.headers.get("x-central-signature"),mac(body));assert.equal(JSON.parse(body).ingest_sha256,digest(raw));
 assert.equal(await (await handler(requestFor("/wa18/ingest",raw))).text(),body);
 assert.equal(await (await handler(requestFor("/wa18/readback",read))).text(),body);
 const changed={...payload};delete changed.contract_version;
 assert.equal((await handler(requestFor("/wa18/ingest",JSON.stringify({idempotency_key:key,payload:changed})))).status,409);
 assert.equal(await (await handler(requestFor("/wa18/readback",read))).text(),body);
 assert.equal(effects,1);assert.equal(calls,6);
});
test("upstream failures never generate signed success",async()=>{
 for(const f of [async()=>{throw Error("secret fixture")},async()=>reply({code:"XX000"},500),async()=>reply({kind:"committed",receipt:{} }),async()=>new Response("x".repeat(65537))]){
  const r=await createQaHandler(config,f)(requestFor("/wa18/ingest",raw));assert.equal(r.status,503);assert.equal(r.headers.has("x-central-signature"),false);
 }
});
test("local HTTP adapter preserves exact bytes and rejects wrong host and path",async()=>{
 const server=createHttpServer(config,async req=>new Response(await req.text()));
 server.listen(0,"127.0.0.1");await once(server,"listening");
 try{
  const send=(host,path,body=raw)=>new Promise((resolve,reject)=>{
   const req=request({hostname:"127.0.0.1",port:server.address().port,path,method:"POST",headers:{host,"content-type":"application/json","x-oasis-signature":mac(body),"content-length":Buffer.byteLength(body)}},res=>{
    const chunks=[];res.on("data",c=>chunks.push(c));res.on("end",()=>resolve([res.statusCode,Buffer.concat(chunks).toString()]));});
   req.on("error",reject);req.end(body);
  });
  assert.deepEqual(await send(new URL(origin).host,"/wa18/ingest"),[200,raw]);
  assert.equal((await send("wrong.invalid","/wa18/ingest"))[0],404);
  assert.equal((await send(new URL(origin).host,"/wa18/ingest?x=1"))[0],404);
  assert.equal((await send(new URL(origin).host,"/wa18/ingest","x".repeat(65537)))[0],413);
 }finally{await new Promise(resolve=>server.close(resolve));}
});
