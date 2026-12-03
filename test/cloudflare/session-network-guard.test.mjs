import test from "node:test";
import assert from "node:assert/strict";
import { createHash,createHmac } from "node:crypto";
import { serveSessionNetworkGuard,protectedOperation } from "../../cloudflare/session-network-guard.mjs";

const project="https://wpoigmywpewrrbudqhgh.supabase.co";
const env={APP_ENV:"staging",SUPABASE_URL:project,SUPABASE_ANON_KEY:"test-public-key",SESSION_GUARD_EDGE_SECRET:"test-only-key-with-at-least-32-characters"};
const token="header.payload.signature";
const grant="550e8400-e29b-41d4-a716-446655440000";
const ip="198.51.100.7";
const makeRequest=(path="/api/session-guard",headers={},method="POST")=>new Request("https://sharemarium-staging.sharemarium.workers.dev"+path,{
  method,headers:{"Authorization":"Bearer "+token,"cf-connecting-ip":ip,"Content-Type":"application/json",...headers},
  ...(method==="GET"?{}:{body:JSON.stringify({title:"example"})}),
});
const expectedHmac=value=>createHmac("sha256",env.SESSION_GUARD_EDGE_SECRET).update(value).digest("hex");

test("heartbeat signs only trusted ingress evidence and never returns an operation grant",async()=>{
  let calls=0;
  const response=await serveSessionNetworkGuard(makeRequest("/api/session-guard",{
    "x-forwarded-for":"203.0.113.99","x-real-ip":"203.0.113.98","x-sharemarium-operation-grant":"forged",
  }),env,async(url,init)=>{
    calls++;
    assert.equal(url,project+"/functions/v1/session-guard");
    assert.equal(init.headers.Authorization,"Bearer "+token);
    assert.equal(init.headers["x-forwarded-for"],undefined);
    const proof=JSON.parse(init.body);
    assert.equal(proof.digest,expectedHmac("network-v1\n"+ip));
    assert.equal(proof.signature,expectedHmac(["guard-v1",proof.ts,createHash("sha256").update(token).digest("hex"),proof.digest,"",""].join("\n")));
    return Response.json({sessionActive:true,networkVerified:true,grant});
  });
  assert.equal(calls,1);
  assert.equal(response.status,200);
  assert.deepEqual(await response.json(),{ok:true,sessionActive:true,networkVerified:true});
});

test("mutation grant is scoped to the real operation and never exposed to the caller",async()=>{
  let calls=0;
  const response=await serveSessionNetworkGuard(makeRequest("/api/session-protected/rest/v1/posts?id=eq.1",{
    "x-sharemarium-operation-grant":"client-forgery",
  },"PATCH"),env,async(url,init)=>{
    calls++;
    if(calls===1){
      assert.equal(url,project+"/functions/v1/session-guard");
      const proof=JSON.parse(init.body);
      assert.equal(proof.method,"PATCH");
      assert.equal(proof.path,"/posts");
      assert.equal(proof.signature,expectedHmac(["guard-v1",proof.ts,createHash("sha256").update(token).digest("hex"),proof.digest,"PATCH","/posts"].join("\n")));
      return Response.json({sessionActive:true,networkVerified:true,grant});
    }
    assert.equal(url,project+"/rest/v1/posts?id=eq.1");
    assert.equal(init.method,"PATCH");
    assert.equal(init.headers.get("x-sharemarium-operation-grant"),grant);
    assert.deepEqual(JSON.parse(new TextDecoder().decode(init.body)),{title:"example"});
    assert.equal(init.redirect,"manual");
    return Response.json([{id:"1"}],{headers:{"X-Sharemarium-Operation-Grant":grant}});
  });
  assert.equal(calls,2);
  assert.equal(response.status,200);
  assert.equal(response.headers.get("x-sharemarium-operation-grant"),null);
  assert.equal(response.headers.get("cache-control"),"no-store");
  assert.deepEqual(await response.json(),[{id:"1"}]);
});

test("network change stops the mutation before it reaches Supabase",async()=>{
  let calls=0;
  const response=await serveSessionNetworkGuard(makeRequest("/api/session-protected/rest/v1/posts"),env,async()=>{
    calls++;
    return Response.json({error:"network_changed"},{status:401});
  });
  assert.equal(calls,1);
  assert.equal(response.status,401);
  assert.equal(response.headers.get("x-sharemarium-session-guard"),"network_changed");
});

test("unconfigured guard, worker subrequests, unsupported paths and schemas fail closed",async()=>{
  const forbidden=async()=>{throw Error("unexpected upstream request");};
  assert.equal((await serveSessionNetworkGuard(makeRequest(),{...env,SESSION_GUARD_EDGE_SECRET:""},forbidden)).status,503);
  assert.equal((await serveSessionNetworkGuard(makeRequest("/api/session-guard",{"cf-worker":"another-worker.example"}),env,forbidden)).status,503);
  assert.equal((await serveSessionNetworkGuard(makeRequest("/api/session-guard",{"cf-connecting-ip":"2a06:98c0:3600::103"}),env,forbidden)).status,503);
  assert.equal((await serveSessionNetworkGuard(makeRequest("/api/session-protected/rest/v1/posts",{"content-profile":"graphql_public"}),env,forbidden)).status,403);
  assert.equal(protectedOperation("/api/session-protected/functions/v1/billing-webhook","POST"),null);
  assert.equal(protectedOperation("/api/session-protected/auth/v1/user","PUT"),null);
  assert.equal(protectedOperation("/api/session-protected/rest/v1/posts","GET"),null);
  assert.equal(protectedOperation("/api/session-protected/rest/v1/rpc/toggle_want_to_read","POST").path,"/rpc/toggle_want_to_read");
});
