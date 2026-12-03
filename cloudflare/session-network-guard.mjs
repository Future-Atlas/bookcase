const encoder = new TextEncoder();
const PROJECTS = Object.freeze({
  production: "https://jeyxadmkbzgpkveomesz.supabase.co",
  staging: "https://wpoigmywpewrrbudqhgh.supabase.co",
});
export const PROTECTED_FUNCTIONS = new Set([
  "delete-account", "admin-delete-account", "totp-recovery",
  "billing-checkout", "billing-cancel-subscription", "billing-change-plan",
]);
const METHODS = new Set(["POST", "PUT", "PATCH", "DELETE"]);
const MAX_BODY = 6 * 1024 * 1024;
const hex = bytes => Array.from(new Uint8Array(bytes), n => n.toString(16).padStart(2,"0")).join("");
const sha256 = async value => hex(await crypto.subtle.digest("SHA-256", encoder.encode(value)));
async function hmac(secret, text) {
  const key = await crypto.subtle.importKey("raw", encoder.encode(secret), {name:"HMAC",hash:"SHA-256"}, false, ["sign"]);
  return hex(await crypto.subtle.sign("HMAC", key, encoder.encode(text)));
}
export function protectedOperation(path, method) {
  if (!METHODS.has(method)) return null;
  const rest = /^\/api\/session-protected\/rest\/v1(\/(?:rpc\/)?[a-zA-Z0-9_]+)$/.exec(path);
  if (rest) return { target: "/rest/v1" + rest[1], method, path: rest[1] };
  const fn = /^\/api\/session-protected\/functions\/v1\/([a-z0-9-]+)$/.exec(path);
  if (fn && method === "POST" && PROTECTED_FUNCTIONS.has(fn[1])) {
    return { target: "/functions/v1/" + fn[1], method, path: "/functions/" + fn[1] };
  }
  const storage = /^\/api\/session-protected\/storage\/v1\/object\/avatars(?:\/[a-zA-Z0-9_.-]+(?:\/[a-zA-Z0-9_.-]+)*)?$/.exec(path);
  if (storage && !path.split("/").some(s=>s===".."||s===".")) {
    return { target: path.slice("/api/session-protected".length), method: "", path: "" };
  }
  return null;
}
function result(status, error, reason = null) {
  const headers = {"Cache-Control":"no-store"};
  if (reason) headers["X-Sharemarium-Session-Guard"] = reason;
  return Response.json({error}, {status,headers});
}
async function boundedBody(request) {
  if (!request.body) return null;
  const reader = request.body.getReader();
  const chunks = [];
  let bytes = 0;
  try {
    while (true) {
      const {done,value} = await reader.read();
      if (done) break;
      bytes += value.byteLength;
      if (bytes > MAX_BODY) { await reader.cancel(); return undefined; }
      chunks.push(value);
    }
  } finally { reader.releaseLock(); }
  const body = new Uint8Array(bytes);
  let offset = 0;
  for (const chunk of chunks) {body.set(chunk,offset);offset+=chunk.byteLength;}
  return body;
}
export async function serveSessionNetworkGuard(request, env, upstream = fetch) {
  const url = new URL(request.url);
  const heartbeat = url.pathname === "/api/session-guard";
  const op = heartbeat ? null : protectedOperation(url.pathname,request.method);
  if ((heartbeat && request.method!=="POST") || (!heartbeat && !op)) {
    return result(405,"invalid_guard_operation");
  }
  const project = PROJECTS[env.APP_ENV];
  const secret = env.SESSION_GUARD_EDGE_SECRET;
  if (!project || env.SUPABASE_URL?.replace(/\/$/,"") !== project ||
      !env.SUPABASE_ANON_KEY || typeof secret!=="string" || secret.length<32) {
    return result(503,"session_guard_unconfigured");
  }
  const token = request.headers.get("Authorization")?.match(/^Bearer\s+([A-Za-z0-9_.-]+)$/i)?.[1];
  if (!token || token.length>16000) return result(401,"unauthorized");
  if (op?.target.startsWith('/rest/v1/') && request.headers.has('content-profile') &&
      request.headers.get('content-profile') !== 'public') return result(403,'unsupported_schema');
  // Only the Cloudflare-controlled ingress IP is trusted. Never forward
  // browser-supplied IP or grant headers; reject Worker-to-Worker IP evidence.
  const ip = request.headers.get("cf-connecting-ip")?.trim().toLowerCase();
  if (!ip || ip.length>64 || !/^[0-9a-f:.]+$/.test(ip) ||
      ip==="2a06:98c0:3600::103" || request.headers.has("cf-worker")) {
    return result(503,"trusted_network_unavailable");
  }
  const body = heartbeat ? null : await boundedBody(request);
  if (body===undefined) return result(413,"protected_request_too_large");
  const digest = await hmac(secret,"network-v1\n"+ip);
  const ts = String(Math.floor(Date.now()/1000));
  const method = op?.method || "";
  const path = op?.path || "";
  const signature = await hmac(secret,["guard-v1",ts,await sha256(token),digest,method,path].join("\n"));
  let checked;
  try {
    checked = await upstream(project+"/functions/v1/session-guard",{
      method:"POST",redirect:"manual",signal:AbortSignal.timeout(12000),
      headers:{"Authorization":"Bearer "+token,"apikey":env.SUPABASE_ANON_KEY,
        "Content-Type":"application/json"},
      body:JSON.stringify({version:1,ts,digest,method,path,signature}),
    });
  } catch {return result(503,"session_guard_unavailable");}
  const payload = await checked.json().catch(()=>null);
  if (checked.status===401) {
    const reason = payload?.error==="network_changed" ? "network_changed":"session_revoked";
    return result(401,reason,reason);
  }
  if (!checked.ok || payload?.sessionActive!==true || payload?.networkVerified!==true) {
    return result(503,"session_guard_unavailable");
  }
  if (heartbeat) return Response.json({ok:true,sessionActive:true,networkVerified:true},
    {headers:{"Cache-Control":"no-store"}});
  if (method && !/^[0-9a-f-]{36}$/.test(payload?.grant || "")) return result(503,"guard_grant_unavailable");
  const headers = new Headers();
  for (const name of ["accept","content-type","prefer","range","range-unit","content-profile","accept-profile","x-upsert","cache-control","x-client-info"]) {
    const value=request.headers.get(name); if(value!==null)headers.set(name,value);
  }
  headers.set("Authorization","Bearer "+token);
  headers.set("apikey",env.SUPABASE_ANON_KEY);
  if (method) headers.set("X-Sharemarium-Operation-Grant",payload.grant);
  // The grant goes only to the exact approved Supabase project, never to the client.
  try {
    const response=await upstream(project+op.target+url.search,{
      method:request.method,headers,body,redirect:"manual",
    });
    if(response.status>=300&&response.status<400)return result(502,"unexpected_upstream_redirect");
    const outgoing=new Headers(response.headers);
    outgoing.delete("X-Sharemarium-Operation-Grant");
    outgoing.delete("X-Sharemarium-Session-Guard");
    outgoing.set("Cache-Control","no-store");
    return new Response(response.body,{status:response.status,headers:outgoing});
  } catch {return result(502,"protected_operation_unavailable");}
}
