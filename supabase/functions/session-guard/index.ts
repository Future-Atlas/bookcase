import { createClient } from "npm:@supabase/supabase-js@2";

// Browser CORS is defense in depth; Bearer token and live session validation
// are authoritative. Native clients send no Origin.
const ALLOWED_ORIGINS = new Set([
  "https://www.sharemarium.com",
  "https://sharemarium.com",
  "https://staging.sharemarium.com",
  "https://sharemarium-staging.sharemarium.workers.dev",
  "http://localhost:3000",
  "http://localhost:8080",
  "http://127.0.0.1:3000",
  "http://127.0.0.1:8080",
]);

function headersFor(request: Request): Headers {
  const headers = new Headers({
    "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Cache-Control": "no-store",
    "Vary": "Origin",
  });
  const origin = request.headers.get("Origin");
  if (origin && ALLOWED_ORIGINS.has(origin)) {
    headers.set("Access-Control-Allow-Origin", origin);
  }
  return headers;
}

function reply(request: Request, body: Record<string, unknown>, status = 200) {
  return Response.json(body, { status, headers: headersFor(request) });
}

// Called ONLY after auth.getUser(token) has validated the JWT. Decoding it
// here is used to read the signed session_id, never as a replacement for
// getUser's signature and expiry validation.
function signedSessionClaims(token: string, verifiedUserId: string):
    { sessionId: string } | null {
  try {
    const part = token.split(".")[1];
    if (!part) return null;
    const base64 = part.replace(/-/g, "+").replace(/_/g, "/");
    const claims = JSON.parse(atob(base64.padEnd(Math.ceil(base64.length / 4) * 4, "=")));
    const sessionId = claims?.session_id;
    const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
    if (claims?.sub !== verifiedUserId ||
        typeof sessionId !== "string" || !uuidPattern.test(sessionId)) {
      return null;
    }
    return { sessionId };
  } catch {
    return null;
  }
}

const encoder = new TextEncoder();
function hex(bytes: ArrayBuffer) {
  return Array.from(new Uint8Array(bytes), n => n.toString(16).padStart(2,"0")).join("");
}
async function verifyNetworkProof(body: Record<string, unknown>, token: string, secret: string | undefined) {
  if (!secret || secret.length < 32) return null;
  const {ts,digest,method,path,signature} = body;
  if (typeof ts!=="string" || !/^\d{10}$/.test(ts) ||
      Math.abs(Date.now()/1000-Number(ts))>30 ||
      typeof digest!=="string" || !/^[0-9a-f]{64}$/.test(digest) ||
      typeof signature!=="string" || !/^[0-9a-f]{64}$/.test(signature) ||
      typeof method!=="string" || typeof path!=="string" ||
      ((method==="") !== (path==="")) ||
      (method!=="" && (!["POST","PUT","PATCH","DELETE"].includes(method) ||
        !/^\/((rpc\/)?[a-zA-Z0-9_]+|functions\/[a-z0-9-]+)$/.test(path)))) return null;
  const tokenHash=hex(await crypto.subtle.digest("SHA-256",encoder.encode(token)));
  const message=["guard-v1",ts,tokenHash,digest,method,path].join("\n");
  const key=await crypto.subtle.importKey("raw",encoder.encode(secret),{name:"HMAC",hash:"SHA-256"},false,["verify"]);
  const bytes=Uint8Array.from(signature.match(/.{2}/g)!, s=>parseInt(s,16));
  const valid=await crypto.subtle.verify("HMAC",key,bytes,encoder.encode(message));
  return valid ? {digest,method,path} : null;
}

Deno.serve(async (request) => {
  if (request.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: headersFor(request) });
  }
  if (request.method !== "POST") {
    return reply(request, { error: "method_not_allowed" }, 405);
  }
  const token = request.headers.get("Authorization")?.match(/^Bearer\s+(\S+)$/i)?.[1];
  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!token) return reply(request, { error: "unauthorized" }, 401);
  if (!supabaseUrl || !serviceRoleKey) {
    return reply(request, { error: "session_service_unavailable" }, 503);
  }

  // Caller-supplied IP headers are ignored. Only a cryptographically
  // authenticated Cloudflare ingress observation can change session state.
  const admin = createClient(supabaseUrl, serviceRoleKey, {
    auth: { autoRefreshToken: false, persistSession: false },
  });
  const { data: userData, error: userError } = await admin.auth.getUser(token);
  const userId = userData?.user?.id;
  if (userError && (userError.status == null || userError.status >= 500)) {
    return reply(request, { error: "session_service_unavailable" }, 503);
  }
  if (userError || !userId) return reply(request, { error: "unauthorized" }, 401);
  const signedClaims = signedSessionClaims(token, userId);
  if (!signedClaims) return reply(request, { error: "invalid_session" }, 401);

  const { data: active, error: sessionError } = await admin.rpc(
    "is_active_auth_session",
    { p_profile_id: userId, p_session_id: signedClaims.sessionId },
  );
  if (sessionError) {
    return reply(request, { error: "session_service_unavailable" }, 503);
  }
  if (active !== true) return reply(request, { error: "session_revoked" }, 401);
  const body = await request.json().catch(() => null);
  // Old clients may still verify session existence but can never register an IP
  // or obtain a mutation grant. Keep this path during the phased rollout.
  if (!body || body.version !== 1) {
    return reply(request, { ok: true, profileId: userId, sessionActive: true });
  }
  const proof = await verifyNetworkProof(body, token, Deno.env.get("SESSION_GUARD_EDGE_SECRET"));
  if (!proof) return reply(request, { error: "invalid_network_proof" }, 403);
  const { data: observation, error: observationError } = await admin.rpc(
    "observe_session_network",
    { p_user: userId, p_session: signedClaims.sessionId,
      p_digest: proof.digest, p_method: proof.method || null, p_path: proof.path || null },
  );
  if (observationError) return reply(request, { error: "session_service_unavailable" }, 503);
  if (observation?.status === "network_changed") {
    // Commit the DB lock first. Even if GoTrue revocation temporarily fails,
    // the old session cannot pass the server-side live-session gate.
    try { await admin.auth.admin.signOut(token, "local"); } catch { /* locked in DB */ }
    return reply(request, { error: "network_changed" }, 401);
  }
  if (observation?.status === "revoked") return reply(request, { error: "session_revoked" }, 401);
  if (observation?.status !== "active") return reply(request, { error: "session_service_unavailable" }, 503);
  return reply(request, { ok: true, profileId: userId, sessionActive: true,
    networkVerified: true, grant: observation.grant ?? null });
});
