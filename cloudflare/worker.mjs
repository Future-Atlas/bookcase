import adEntitlement from "../api/ad-entitlement.js";
import { guardRequest } from "./request-guard.mjs";
import { serveSessionNetworkGuard } from "./session-network-guard.mjs";
import ndl from "../api/ndl.js";
import homeCatalog from "../api/home-catalog.js";
import openbd from "../api/openbd.js";
import bookCovers from "../api/book-covers.js";
import homeAdEligibility from "../api/home-ad-eligibility.js";
import legalSeo from "../api/legal-seo.js";
import postSeo from "../api/post-seo.js";
import postsSeo from "../api/posts-seo.js";
import rakuten from "../api/rakuten.js";
import stagingRakuten from "../api/staging-rakuten.js";
import seo from "../api/seo.js";
import seoHome from "../api/seo-home.js";
import seoRouter from "../api/seo-router.js";
import sitemap from "../api/sitemap.js";

const BOT_PATTERN =
  /(googlebot|mediapartners-google|google-display-ads-bot|bingbot|yandexbot|duckduckbot|baiduspider|twitterbot|facebookexternalhit|facebot|linkedinbot|embedly|quora|slackbot)/i;
const SEO_PATH_PATTERN =
  /^\/(?:featured-books|genre\/.*|book\/.*|user\/.*|users\/.*|profile\/.*|privacy|terms|community-guidelines|infringement-policy|external-transmission|contact|about)$/;
const LEGAL_PATH_PATTERN =
  /^\/(privacy|terms|community-guidelines|infringement-policy|external-transmission)$/;
// Utility and account screens should not appear as independent search results.
const NOINDEX_APP_PATHS = new Set(["/login", "/mypage", "/settings", "/help", "/moderation"]);
const LEGACY_BOOK_REDIRECTS = new Map([
  ["/book/nanji-hoshi-no-gotoku", "/book/9784065281499"],
]);
// Enforce a conservative baseline CSP in production. Flutter Web and the
// currently issued Ninja AdMax tag still require inline scripts and Wasm, so
// those two allowances remain explicit instead of silently permitting every
// third-party script origin. Tightening them further requires moving the
// inline bootstrap/ad code to hashed or nonce-bearing scripts first.
const CSP_ENFORCED = [
  "default-src 'self'",
  "base-uri 'self'",
  "object-src 'none'",
  "frame-ancestors 'none'",
  "form-action 'self'",
  "script-src 'self' 'unsafe-inline' 'wasm-unsafe-eval' https://adm.shinobi.jp https://*.shinobi.jp https://admax.cnobi.jp https://*.cnobi.jp",
  "script-src-attr 'none'",
  "style-src 'self' 'unsafe-inline'",
  "img-src 'self' data: blob: https:",
  "font-src 'self' data:",
  "connect-src 'self' blob: https: wss:",
  "frame-src https:",
  "worker-src 'self' blob:",
  "manifest-src 'self'",
  "upgrade-insecure-requests",
].join("; ");

class VercelResponseAdapter {
  constructor() {
    this.statusCode = 200;
    this.headers = new Headers();
    this.body = "";
  }

  status(code) {
    this.statusCode = Number(code) || 200;
    return this;
  }

  setHeader(name, value) {
    this.headers.set(name, String(value));
    return this;
  }

  json(value) {
    if (!this.headers.has("Content-Type")) {
      this.headers.set("Content-Type", "application/json; charset=utf-8");
    }
    this.body = JSON.stringify(value);
    return this;
  }

  send(value) {
    this.body = value == null ? "" : value;
    return this;
  }

  toResponse() {
    return new Response(this.body, {
      status: this.statusCode,
      headers: this.headers,
    });
  }
}

function queryFromUrl(url) {
  // Avoid inherited '__proto__' and 'constructor' keys from untrusted URLs.
  const query = Object.create(null);
  for (const [key, value] of url.searchParams) {
    if (query[key] == null) {
      query[key] = value;
    } else if (Array.isArray(query[key])) {
      query[key].push(value);
    } else {
      query[key] = [query[key], value];
    }
  }
  return query;
}

function requestHeaders(request) {
  const headers = Object.fromEntries(
    [...request.headers.entries()].map(([key, value]) => [
      key.toLowerCase(),
      value,
    ]),
  );
  const connectingIp = request.headers.get("cf-connecting-ip");
  // Do not forward spoofable browser-supplied X-Forwarded-For/X-Real-IP.
  // The Cloudflare edge supplies the connecting IP for its own requests.
  if (connectingIp) {
    headers["x-real-ip"] = connectingIp;
    headers["x-forwarded-for"] = connectingIp;
  } else {
    delete headers["x-real-ip"];
    delete headers["x-forwarded-for"];
  }
  return headers;
}

function coordinatedRakutenRequest(env) {
  // Fail closed rather than bypassing the per-application-ID global limit.
  if (!env?.RAKUTEN_QUOTA) {
    return async () => new Response('{"error":"rakuten_quota_unavailable"}', {
      status: 503,
      headers: { "Content-Type": "application/json", "Retry-After": "5" },
    });
  }
  return async (url, options = {}) => {
    const appId = new URL(url).searchParams.get("applicationId");
    if (!appId) return new Response('{"error":"invalid_app_id"}', { status: 400 });
    const stub = env.RAKUTEN_QUOTA.get(env.RAKUTEN_QUOTA.idFromName(appId));
    return stub.fetch("https://rakuten-quota.internal/request", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        url,
        origin: options.origin,
      }),
    });
  };
}

async function invoke(handler, request, extraQuery = {}, env = null) {
  const url = new URL(request.url);
  const req = {
    method: request.method,
    headers: requestHeaders(request),
    query: { ...queryFromUrl(url), ...extraQuery },
    url: `${url.pathname}${url.search}`,
    ...(env ? { rakutenRequest: coordinatedRakutenRequest(env) } : {}),
  };
  const res = new VercelResponseAdapter();
  await handler(req, res);
  return res.toResponse();
}

function redirect(request, pathname, status = 308) {
  const target = new URL(request.url);
  target.pathname = pathname;
  return Response.redirect(target, status);
}

function withEnvironmentHeaders(response, env, request) {
  const headers = new Headers(response.headers);
  headers.set("X-Content-Type-Options", "nosniff");
  headers.set("X-Frame-Options", "DENY");
  headers.set("Referrer-Policy", "strict-origin-when-cross-origin");
  headers.set(
    "Permissions-Policy",
    "camera=(), geolocation=(), microphone=(), payment=(), usb=()",
  );
  headers.set("Content-Security-Policy", CSP_ENFORCED);
  const requestUrl = new URL(request.url);
  const hostname = requestUrl.hostname;
  if (env.APP_ENV === "production" && hostname === "www.sharemarium.com") {
    headers.set("Strict-Transport-Security", "max-age=31536000");
  }
  if (env.APP_ENV !== "production" ||
      hostname.endsWith(".workers.dev") ||
      NOINDEX_APP_PATHS.has(requestUrl.pathname)) {
    headers.set("X-Robots-Tag", "noindex, nofollow");
  }
  return new Response(response.body, {
    status: response.status,
    statusText: response.statusText,
    headers,
  });
}

// The public NDL proxy must not repeat the same slow upstream search on
// each visit. Cloudflare Cache API is per data center; in-flight coalescing
// prevents concurrent requests in one isolate from amplifying a timeout.
// Only successful public XML or validated catalog JSON is cacheable;
// providers set short-lived TTLs (10m) so withdrawn metadata expires.
const ndlInFlight = new Map();

async function serveNdl(request, context, { cache, requestHandler, cacheJson = false } = {}) {
  if (request.method !== "GET") {
    return requestHandler ? requestHandler() : invoke(ndl, request);
  }
  const edgeCache = cache === undefined ? globalThis.caches?.default : cache;
  const key = new Request(request.url, { method: "GET" });
  const pending = ndlInFlight.get(key.url);
  if (pending) return (await pending).clone();

  const loading = (async () => {
    if (edgeCache) {
      try {
        const hit = await edgeCache.match(key);
        if (hit) return hit;
      } catch {
        // A cache failure must not break catalog search.
      }
    }
    const response = await (requestHandler
      ? requestHandler()
      : invoke(ndl, request));
    // Never cache 400/429/5xx or JSON errors as empty book results.
    const contentType = response.headers.get("Content-Type") || "";
    if (edgeCache && response.status === 200 &&
        (/^application\/xml\b/i.test(contentType) ||
        (cacheJson && /^application\/json\b/i.test(contentType)))) {
      const store = Promise.resolve()
        .then(() => edgeCache.put(key, response.clone()))
        .catch(() => {});
      if (context?.waitUntil) context.waitUntil(store);
      else await store;
    }
    return response;
  })();

  ndlInFlight.set(key.url, loading);
  try {
    return (await loading).clone();
  } finally {
    if (ndlInFlight.get(key.url) === loading) ndlInFlight.delete(key.url);
  }
}

// A verified public catalog cache hit never reaches the upstream provider.
// Check it before the 24/min catalog *miss* limiter; the 120/min general API
// limiter still applies. Never allow cached API errors or writes to bypass
// the catalog quota.
async function readCachedPublicCatalog(request, cache = globalThis.caches?.default) {
  if (request.method !== "GET" || !cache) return null;
  const path = new URL(request.url).pathname.replace(/\/{2,}/g, "/");
  if (path !== "/api/ndl" && path !== "/api/home-catalog" &&
      path !== "/api/openbd") return null;
  try {
    const key = new Request(request.url, { method: "GET" });
    const hit = await cache.match(key);
    if (!hit || hit.status !== 200) return null;
    const mime = hit.headers.get("Content-Type") || "";
    if (path === "/api/ndl" && !/^application\/xml\b/i.test(mime)) {
      return null;
    }
    if ((path === "/api/home-catalog" || path === "/api/openbd") &&
        !/^application\/json\b/i.test(mime)) {
      return null;
    }
    return hit;
  } catch {
    // Cache API can be unavailable in tests or on an edge: do not serve
    // an error, and keep the normal protected upstream path.
    return null;
  }
}

async function routeRequest(request, env, context) {
  const url = new URL(request.url);
  const path = url.pathname.replace(/\/{2,}/g, "/");

  const canonicalBookPath = LEGACY_BOOK_REDIRECTS.get(path);
  if (canonicalBookPath) {
    return redirect(request, canonicalBookPath);
  }

  if ((env.APP_ENV !== "production" || url.hostname.endsWith(".workers.dev")) && path === "/robots.txt") {
    return new Response("User-agent: *\nDisallow: /\n", {
      headers: { "Content-Type": "text/plain; charset=utf-8" },
    });
  }

  if (path === "/sitemap") return redirect(request, "/sitemap.xml");
  if (path === "/user") return redirect(request, "/users");
  if (path.startsWith("/user/")) {
    return redirect(request, `/users/${path.slice("/user/".length)}`);
  }
  if (path === "/profile") return redirect(request, "/users");
  if (path.startsWith("/profile/")) {
    return redirect(request, `/users/${path.slice("/profile/".length)}`);
  }

  if (path === "/sitemap.xml" || path === "/api/sitemap") {
    return invoke(sitemap, request);
  }
  if (path === "/api/session-guard" || path.startsWith("/api/session-protected/")) {
    return serveSessionNetworkGuard(request, env);
  }
  if (path === "/api/ndl") return serveNdl(request, context);
  if (path === "/api/home-catalog") {
    return serveNdl(request, context, {
      requestHandler: () => invoke(homeCatalog, request),
      cacheJson: true,
    });
  }
  if (path === "/api/openbd") {
    return serveNdl(request, context, {
      requestHandler: () => invoke(openbd, request),
      cacheJson: true,
    });
  }
  if (path === "/api/book-covers") return invoke(bookCovers, request);
  if (path === "/api/rakuten") {
    // Approved Cloudflare environments use server-owned credentials and the
    // global per-app quota Durable Object; never call Rakuten per card.
    if (!new Set(["staging", "production"]).has(env.APP_ENV)) {
      return new Response(JSON.stringify({ error: "catalog_migrated" }), {
        status: 410,
        headers: { "Content-Type": "application/json", "Cache-Control": "no-store" },
      });
    }
    return invoke(stagingRakuten.createHandler({
      env,
      request: coordinatedRakutenRequest(env),
    }), request);
  }
  if (path === "/api/ad-entitlement") {
    return invoke(adEntitlement, request);
  }
  if (path === "/api/home-ad-eligibility") {
    return invoke(homeAdEligibility, request);
  }
  if (path === "/api/posts-seo") return invoke(postsSeo, request);
  if (path === "/api/post-seo") return invoke(postSeo, request);
  if (path === "/api/legal-seo") return invoke(legalSeo, request);
  if (path === "/api/seo-home") return invoke(seoHome, request, {}, env);
  if (path === "/api/seo") return invoke(seo, request, {}, env);
  if (path === "/api/seo-router") return invoke(seoRouter, request, {}, env);

  const userAgent = request.headers.get("user-agent") || "";
  const isCrawler = BOT_PATTERN.test(userAgent);
  if (path === "/posts" && isCrawler) {
    return invoke(postsSeo, request);
  }
  const postMatch = /^\/posts\/([^/]+)$/.exec(path);
  if (postMatch && isCrawler) {
    return invoke(postSeo, request, {
      post_id: decodeURIComponent(postMatch[1]),
    });
  }

  if (url.searchParams.get("seo_preview") === "1") {
    return invoke(seoRouter, request, { path }, env);
  }
  if (isCrawler && (path === "/" || SEO_PATH_PATTERN.test(path))) {
    if (LEGAL_PATH_PATTERN.test(path)) {
      return invoke(legalSeo, request, { path: path.slice(1) });
    }
    return invoke(seoRouter, request, { path }, env);
  }

  return env.ASSETS.fetch(request);
}

export default {
  async fetch(request, env, context) {
    try {
      const url = new URL(request.url);
      if (url.protocol === "http:") {
        url.protocol = "https:";
        return Response.redirect(url.toString(), 308);
      }
      const cachedCatalog = await readCachedPublicCatalog(request);
      const block = await guardRequest(request, env, {
        isCrawler: BOT_PATTERN.test(request.headers.get("user-agent") || ""),
        seoPath: SEO_PATH_PATTERN.test(url.pathname),
        catalogCacheHit: cachedCatalog !== null,
      });
      if (block) return withEnvironmentHeaders(block, env, request);
      // A cached, public, previously successful response consumes no
      // catalog-miss quota, but has passed the general API rate guard.
      return withEnvironmentHeaders(
        cachedCatalog ?? await routeRequest(request, env, context),
        env,
        request,
      );
    } catch {
      return withEnvironmentHeaders(
        new Response("Internal Server Error", { status: 500 }),
        env,
        request,
      );
    }
  },
};

export const _test = {
  BOT_PATTERN,
  LEGACY_BOOK_REDIRECTS,
  SEO_PATH_PATTERN,
  VercelResponseAdapter,
  queryFromUrl,
  routeRequest,
  serveNdl,
  readCachedPublicCatalog,
};

// Wrangler Durable Object binding targets the entrypoint's named export.
export { RakutenCoordinator } from "./rakuten-coordinator.mjs";
