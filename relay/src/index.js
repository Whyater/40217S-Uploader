import { DurableObject } from "cloudflare:workers";
import { DEFAULT_ROBOT, listedRobot, robotOf } from "../../web/robots.js";

const REPOSITORY = "Whyater/40217S-Robot-Data";
const MAX_REQUEST_BYTES = 1_000_000;
const MAX_BODY_CHARS = 600_000;
const MAX_ISSUE_CHARS = 60_000;
const MAX_PARTS = 12; // 600000 chars always fits: part headers and whole-line packing waste far less than 2 parts
const MAX_RECORDED_BYTES = 10_000_000;
const PAGES_ORIGIN = "https://whyater.github.io";
const TEAM_LABEL = "team";
// Runs from the practice page, sent by the apps. Never labelled "team" and never titled "Robot data", so nothing that
// reads the robot's results takes one for a robot run.
const SIMULATED_LABEL = "simulated";
const PRACTICE_TITLE = /^Practice run \d{4}-\d{2}-\d{2} \(simulated\)$/;
const CORS_HEADERS = {
  "Access-Control-Allow-Origin": PAGES_ORIGIN,
  "Access-Control-Allow-Methods": "GET, OPTIONS",
  "Access-Control-Allow-Headers": "X-Team-Code",
};
const RESULTS_CORS_HEADERS = {
  "Access-Control-Allow-Origin": PAGES_ORIGIN,
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Access-Control-Allow-Headers": "X-Team-Code, X-Scourge-Client, Content-Type",
};
const BUILD_TAG = /^(?!latest$)[\w.-]{1,100}$/;
const PLAN_KIND = "proposed-auto-plan";
const PLAN_LABEL = "proposed-auto-plan";
const PLAN_TITLE = "Proposed auto plan: ";
const MAX_PLAN_BYTES = 200_000;
const PLAN_CORS_HEADERS = {
  "Access-Control-Allow-Origin": PAGES_ORIGIN,
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Access-Control-Allow-Headers": "X-Team-Code, X-Scourge-Client, Content-Type",
};

// Alliance partners. The list lives in one MAP key; partners read only the match auton prediction.
const PARTNERS_KEY = "partners";
const MAX_PARTNERS = 20;
const PARTNER_NAME_MAX = 40;
const PARTNER_CODE_MIN = 8; // for a new or changed password; shorter ones saved earlier keep working
const PARTNER_CODE_MAX = 64;
const MAX_PARTNER_BODY = 4_000;
// A pinned partner build is a release tag, like build-70-abc1234.
const RELEASE_TAG = /^build-\d{1,7}-[0-9a-f]{7,40}$/;
// Each partner team has its own list of route ids it may see. Teams saved before the lists existed get the 15 s
// match autonomous from both starting tiles (sim_export.py's plan()), which is all a partner saw before.
const DEFAULT_PARTNER_ROUTES = ["awp-L", "awp-R"];
const ROUTE_ID = /^[A-Za-z0-9_.-]{1,40}$/;
const MAX_PARTNER_ROUTES = 30;
const ROUTE_NAME_MAX = 60;
const MAX_ROUTE_CHOICES = 100;
const MAX_ROUTE_SAMPLES = 5_000;
const MAX_ROUTE_EVENTS = 500;
const PARTNERS_CORS_HEADERS = {
  "Access-Control-Allow-Origin": PAGES_ORIGIN,
  "Access-Control-Allow-Methods": "GET, POST, DELETE, OPTIONS",
  "Access-Control-Allow-Headers": "X-Team-Code, Content-Type",
};
const PARTNER_CORS_HEADERS = {
  "Access-Control-Allow-Origin": PAGES_ORIGIN,
  "Access-Control-Allow-Methods": "GET, OPTIONS",
  "Access-Control-Allow-Headers": "X-Partner-Code",
};

function jsonResponse(payload, status) {
  return new Response(JSON.stringify(payload), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

function splitDataLines(data) {
  const lines = data.match(/[\s\S]*?(?:\r\n|\n|$)/g)?.filter(Boolean) ?? [];
  return lines;
}

function makeParts(header, data, lineEnding) {
  const lines = splitDataLines(data);

  for (let partCount = 2; partCount <= MAX_PARTS; partCount += 1) {
    const chunks = [];
    let current = "";

    for (const line of lines) {
      let index = chunks.length;
      let capacity = MAX_ISSUE_CHARS - `${header} (part ${index + 1} of ${partCount})${lineEnding}${lineEnding}`.length;
      if (current && current.length + line.length > capacity) {
        chunks.push(current);
        current = "";
        index = chunks.length;
        capacity = MAX_ISSUE_CHARS - `${header} (part ${index + 1} of ${partCount})${lineEnding}${lineEnding}`.length;
      }
      if (line.length > capacity) return null;
      current += line;
    }
    if (current) chunks.push(current);

    if (chunks.length === partCount) {
      return chunks.map((chunk, index) => ({
        titleSuffix: ` (part ${index + 1} of ${partCount})`,
        body: `${header} (part ${index + 1} of ${partCount})${lineEnding}${lineEnding}${chunk}`,
      }));
    }
  }
  return null;
}

async function readRequestBody(request, maxBytes = MAX_REQUEST_BYTES) {
  const contentLength = request.headers.get("Content-Length");
  if (contentLength !== null) {
    const parsedLength = Number(contentLength);
    if (!Number.isFinite(parsedLength) || parsedLength > maxBytes) {
      return { error: jsonResponse({ ok: false, error: "request too large" }, 413) };
    }
  }

  const bytes = await request.arrayBuffer();
  if (bytes.byteLength > maxBytes) {
    return { error: jsonResponse({ ok: false, error: "request too large" }, 413) };
  }
  return { text: new TextDecoder().decode(bytes) };
}

function mapResponse(payload, status) {
  return new Response(JSON.stringify(payload), {
    status,
    headers: { "Content-Type": "application/json", "Cache-Control": "no-store", ...CORS_HEADERS },
  });
}

function sameSecret(given, secret) {
  const a = new TextEncoder().encode(given ?? "");
  const b = new TextEncoder().encode(secret);
  if (a.length !== b.length) return false;
  let difference = 0;
  for (let i = 0; i < a.length; i += 1) difference |= a[i] ^ b[i];
  return difference === 0;
}

const clientIp = (request) => request.headers.get("CF-Connecting-IP") || "unknown";

// The eight groups of an IPv6 address, or null for IPv4 (or anything unreadable as IPv6).
function ipv6Groups(ip) {
  if (!ip.includes(":")) return null;
  const halves = ip.split("%")[0].toLowerCase().split("::");
  if (halves.length > 2) return null;
  const head = halves[0] ? halves[0].split(":") : [];
  const tail = halves.length === 2 && halves[1] ? halves[1].split(":") : [];
  // An IPv4 tail (::ffff:1.2.3.4) takes two groups.
  const width = tail.length && tail[tail.length - 1].includes(".") ? tail.length + 1 : tail.length;
  const groups = halves.length === 2 ? [...head, ...Array(Math.max(0, 8 - head.length - width)).fill("0"), ...tail] : head;
  while (groups.length < 8) groups.push("0");
  return groups.map((g) => (/^[0-9a-f]{1,4}$/.test(g) ? g.replace(/^0+(?=.)/, "") : "x"));
}

// The rate limit key for an address. One IPv6 user usually holds a whole /64, so an IPv6 address counts as its
// /64 (the first four groups); an IPv4 address counts as itself.
function ipKey(request) {
  const ip = clientIp(request);
  const groups = ipv6Groups(ip);
  if (!groups) return ip.includes(":") ? ip.toLowerCase() : ip;
  return `${groups.slice(0, 4).join(":")}::/64`;
}

// An IPv6 address's /48 (one site usually holds a whole /48), or null for IPv4.
function ip48Key(request) {
  const groups = ipv6Groups(clientIp(request));
  return groups ? `${groups.slice(0, 3).join(":")}::/48` : null;
}

/* ---------- rate limits: one Durable Object per limiter and key ---------- */

// The Workers rate limiting bindings count per machine and per Cloudflare location and sync in the background,
// so in production they never refused anything (36 wrong logins and 190 wrong partner passwords in about a
// minute from one address all got 401). A Durable Object is one instance worldwide with strongly consistent
// storage, so its count is exact. Each limiter name and key gets its own object, holding one fixed window.
export class RateLimiter extends DurableObject {
  // Counts this call, then says whether it is still inside the limit. Every call counts, refused ones too.
  async hit(limit, periodSeconds) {
    if (!Number.isInteger(limit) || limit < 0 || !(periodSeconds > 0)) throw new Error("bad limit");
    const now = Date.now();
    let window = await this.ctx.storage.get("window");
    // A new window once the old one is over (or the clock went backward).
    if (!window || now >= window.start + periodSeconds * 1000 || now < window.start) window = { start: now, count: 0 };
    window.count += 1;
    await this.ctx.storage.put("window", window);
    return { success: window.count <= limit, count: window.count };
  }
}

// The limits, by the names the old [[ratelimits]] bindings had: [calls per period, period in seconds].
const RATE_LIMITS = {
  LIMITER: [10, 60], // sends, and changes to the partner list
  LIMITER_READ: [30, 60], // map reads and partner passwords
  LIMITER_LOGIN: [10, 60], // sign-ins per address and per IPv6 /48
  LIMITER_LOGIN_ALL: [60, 60], // every sign-in everywhere
};

// A limiter with the same .limit({ key }) -> { success } shape as a rate limiting binding, counted by RATE_DO.
// If the Durable Object can't be reached the answer is { success: false, unavailable: true }: the request is
// refused (503), never let through uncounted.
export function makeLimiter(env, name, limit, period) {
  return {
    async limit({ key }) {
      try {
        const stub = env.RATE_DO.get(env.RATE_DO.idFromName(`${name}|${key}`));
        const result = await stub.hit(limit, period);
        return { success: result?.success === true };
      } catch {
        return { success: false, unavailable: true };
      }
    },
  };
}

// With RATE_DO bound, every limiter is the Durable Object one. Without it (an older deploy, or before lockdown)
// the old bindings stay as they were; lockdown refuses to run without RATE_DO (lockdownConfigured). One wrapped
// env per env object, so whatever is keyed by env (the GitHub answer memos) is still shared between requests.
const limitedEnvs = new WeakMap();
function withLimiters(env) {
  if (!env?.RATE_DO) return env;
  let wrapped = limitedEnvs.get(env);
  if (!wrapped) {
    wrapped = Object.create(env);
    for (const [name, [limit, period]] of Object.entries(RATE_LIMITS)) wrapped[name] = makeLimiter(env, name, limit, period);
    limitedEnvs.set(env, wrapped);
  }
  return wrapped;
}

const TRY_AGAIN = { ok: false, error: "try again" };

/* ---------- team auth: the X-Team-Code header or the session cookie ---------- */

const SESSION_COOKIE = "scourge_session";
const SESSION_SECONDS = 30 * 24 * 60 * 60;
const SESSION_VALUE = /^v1\.(\d{1,12})\.([A-Za-z0-9_-]{43})$/;
const MUTATING_METHODS = new Set(["POST", "PUT", "DELETE", "PATCH"]);
const MAX_LOGIN_BODY = 2_000;

function base64url(buffer) {
  let text = "";
  for (const byte of new Uint8Array(buffer)) text += String.fromCharCode(byte);
  return btoa(text).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

// The key comes from UPLOADER_PASSWORD and INGEST_TOKEN, so changing either signs everyone out. INGEST_TOKEN is a
// long random secret nobody types, so a stolen token can't be used to test password guesses offline. Lockdown
// refuses to run without it (lockdownConfigured), so there is no weaker key without it.
const sessionKeyText = (env) => `scourge-session-v1:${env.INGEST_TOKEN}:${env.UPLOADER_PASSWORD}`;

async function sessionSignature(env, exp) {
  const raw = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(sessionKeyText(env)));
  const key = await crypto.subtle.importKey("raw", raw, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return base64url(await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(`v1.${exp}`)));
}

// A new session token, { token, exp }. The same token goes in the cookie and in the JSON answer.
async function makeSession(env, nowMs = Date.now()) {
  const exp = Math.floor(nowMs / 1000) + SESSION_SECONDS;
  return { token: `v1.${exp}.${await sessionSignature(env, String(exp))}`, exp };
}

function sessionCookie(value, maxAge) {
  return `${SESSION_COOKIE}=${value}; Max-Age=${maxAge}; Path=/; HttpOnly; Secure; SameSite=Strict`;
}

function cookieValues(request, name) {
  const values = [];
  for (const part of (request.headers.get("Cookie") ?? "").split(";")) {
    const eq = part.indexOf("=");
    if (eq > 0 && part.slice(0, eq).trim() === name) values.push(part.slice(eq + 1).trim());
  }
  return values;
}

// The token's expiry (unix seconds) when it is valid, otherwise 0.
async function validSession(value, env) {
  const match = SESSION_VALUE.exec(value);
  if (!match) return 0;
  const exp = Number(match[1]);
  const now = Math.floor(Date.now() / 1000);
  // Expired, or further out than any token this relay issues.
  if (exp <= now || exp > now + SESSION_SECONDS + 300) return 0;
  return sameSecret(match[2], await sessionSignature(env, match[1])) ? exp : 0;
}

// The lockdown switch. Unset (or empty): every route that existed before behaves exactly as it did, and the new
// ones answer 503. Set: one password, UPLOADER_PASSWORD, gates the whole uploader and TEAM_CODE stops working.
const lockdownOn = (env) => typeof env?.UPLOADER_PASSWORD === "string" && env.UPLOADER_PASSWORD.length > 0;
// The plain var LOCKDOWN = "required" makes lockdown mandatory: from then on a missing or weak UPLOADER_PASSWORD
// shuts everything (500) instead of quietly reopening the old open mode.
const lockdownRequired = (env) => env?.LOCKDOWN === "required";

// UPLOADER_PASSWORD rules: printable ASCII only, no space at either end, at least 12 characters that are not
// spaces, at least 8 different characters.
const MIN_UPLOADER_PASSWORD = 12;
const MIN_DISTINCT_CHARACTERS = 8;
function strongPassword(password) {
  if (typeof password !== "string" || !/^[\x20-\x7e]+$/.test(password)) return false;
  if (password !== password.trim()) return false;
  if (password.replace(/ /g, "").length < MIN_UPLOADER_PASSWORD) return false;
  return new Set(password).size >= MIN_DISTINCT_CHARACTERS;
}

// Lockdown only runs when everything it leans on is there; otherwise every route but CI's ingest answers 500, and
// nothing opens up or falls back to a weaker key.
// The sign-in limits need RATE_DO: the old rate limiting bindings were measured not refusing anything.
const lockdownConfigured = (env) => strongPassword(env.UPLOADER_PASSWORD) && Boolean(env.INGEST_TOKEN) && Boolean(env.RATE_DO);

// The password team auth compares against in the current mode.
const teamSecret = (env) => (lockdownOn(env) ? env.UPLOADER_PASSWORD : env?.TEAM_CODE);

function notSetUp(html = false) {
  if (html) {
    return new Response("<!doctype html><meta charset=\"utf-8\"><title>Not available</title><p>Not available yet.</p>\n", {
      status: 503,
      headers: { "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff" },
    });
  }
  return noStoreJson({ ok: false, error: "not set up" }, 503);
}

// Every gated route asks this. Returns { ok: true, via, exp } or { ok: false, status, error }. Fails closed when
// the password is not set.
// Before lockdown: only the X-Team-Code header equal to TEAM_CODE, exactly as it always was (the old routes keep
// their own limits).
// In lockdown the password is never checked here, only at the rate-limited POST /login. Every other route takes
// the session token that /login hands out, as the cookie or in the X-Scourge-Session header. The token is an
// HMAC, so it can't be guessed, and X-Team-Code is not accepted at all.
async function teamAuth(request, env) {
  const secret = teamSecret(env);
  if (!secret) return { ok: false, status: 500, error: "relay not configured" };
  if (!lockdownOn(env)) {
    const given = request.headers.get("X-Team-Code");
    if (given && sameSecret(given, secret)) return { ok: true, via: "header" };
    return { ok: false, status: 401, error: "wrong team code" };
  }
  const header = request.headers.get("X-Scourge-Session");
  if (header) {
    const exp = await validSession(header.trim(), env);
    // A header can't be added by another site's page without a CORS preflight, so no CSRF check is needed.
    if (exp) return { ok: true, via: "header", exp };
  }
  for (const value of cookieValues(request, SESSION_COOKIE).slice(0, 3)) {
    const exp = await validSession(value, env);
    if (exp) {
      // A cookie rides along on requests other sites start; a custom header can't without a CORS preflight.
      if (MUTATING_METHODS.has(request.method) && !request.headers.get("X-Scourge-Client")) {
        return { ok: false, status: 403, error: "missing X-Scourge-Client" };
      }
      return { ok: true, via: "cookie", exp };
    }
  }
  return { ok: false, status: 401, error: "sign in first" };
}

function noStoreJson(payload, status, extra = {}) {
  return new Response(JSON.stringify(payload), {
    status,
    headers: { "Content-Type": "application/json", "Cache-Control": "no-store", ...extra },
  });
}

// The one place the password is checked. Every attempt, right or wrong, counts against the limit before the
// compare (LIMITER_LOGIN, about 10 per minute per address), so a guesser gets no answer once it runs out.
async function handleLogin(request, env) {
  if (!lockdownOn(env)) return notSetUp();
  // Up to three counts, all before the body is read: the address (an IPv6 /64) and, for IPv6, its /48 (10 per
  // minute each, LIMITER_LOGIN); then, only if both allow it, every sign-in everywhere (60 per minute,
  // LIMITER_LOGIN_ALL). A try the address limit refuses never reaches the global count, so one address adds at
  // most 10 a minute to it and can't lock everyone else out alone. Any count running out answers 429; a count
  // that can't be reached answers 503.
  const net48 = ip48Key(request);
  const local = [env.LIMITER_LOGIN.limit({ key: `login:${ipKey(request)}` })];
  if (net48) local.push(env.LIMITER_LOGIN.limit({ key: `login48:${net48}` }));
  const results = await Promise.all(local);
  if (results.some((r) => r?.unavailable)) return noStoreJson(TRY_AGAIN, 503);
  if (results.every((r) => r?.success)) results.push(await env.LIMITER_LOGIN_ALL.limit({ key: "login:all" }));
  if (results.some((r) => r?.unavailable)) return noStoreJson(TRY_AGAIN, 503);
  if (results.some((r) => !r?.success)) return noStoreJson({ ok: false, error: "too many tries" }, 429);
  const bodyRead = await readRequestBody(request, MAX_LOGIN_BODY);
  if (bodyRead.error) return noStoreJson({ ok: false, error: "request too large" }, 413);
  let code;
  try {
    code = JSON.parse(bodyRead.text)?.code;
  } catch {
    return noStoreJson({ ok: false, error: "invalid JSON" }, 400);
  }
  // A code the installer could never send (not printable ASCII, or over 128 characters) is simply wrong.
  if (typeof code !== "string" || code.length > 128 || !/^[\x20-\x7e]*$/.test(code) || !sameSecret(code, env.UPLOADER_PASSWORD)) {
    return noStoreJson({ ok: false, error: "wrong password" }, 401);
  }
  const { token, exp } = await makeSession(env);
  return noStoreJson({ ok: true, session: token, expires: exp }, 200, { "Set-Cookie": sessionCookie(token, SESSION_SECONDS) });
}

function handleLogout() {
  return new Response(null, { status: 204, headers: { "Set-Cookie": sessionCookie("", 0), "Cache-Control": "no-store" } });
}

async function handleSession(request, env) {
  if (request.method !== "GET") return noStoreJson({ ok: false, error: "method not allowed" }, 405);
  const auth = await teamAuth(request, env);
  if (!auth.ok) return noStoreJson({ ok: false, error: auth.error }, auth.status);
  return noStoreJson({ ok: true, expires: auth.exp }, 200);
}

/* ---------- the sign-in page ---------- */

// Self-contained on purpose: nothing from web/, no app names, no links to app files.
function loginPageHtml(nonce) {
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex, nofollow">
<meta name="color-scheme" content="dark">
<title>Sign in | 40217S Scourge</title>
<style nonce="${nonce}">
*{box-sizing:border-box}
html,body{margin:0;height:100%}
body{display:flex;align-items:center;justify-content:center;padding:24px 16px;background:#0f1115;color:#e6e8ec;
font:15px/1.45 -apple-system,BlinkMacSystemFont,"Segoe UI",system-ui,Roboto,"Helvetica Neue",Arial,sans-serif}
main{width:100%;max-width:340px;background:#171a21;border:1px solid #262b35;border-radius:12px;padding:28px 24px}
h1{margin:0 0 4px;font-size:19px;font-weight:600;letter-spacing:.01em}
p{margin:0 0 20px;color:#9aa1ac;font-size:14px}
label{display:block;margin-bottom:6px;font-size:13px;color:#c3c8d0}
input{width:100%;padding:10px 12px;border-radius:8px;border:1px solid #333a47;background:#0f1115;color:#e6e8ec;font:inherit}
input:focus{outline:2px solid #4a6fe3;outline-offset:1px;border-color:#4a6fe3}
button{width:100%;margin-top:14px;padding:10px 12px;border:0;border-radius:8px;background:#3056d3;color:#fff;font:inherit;font-weight:600;cursor:pointer}
button:hover{background:#3a62e0}
button:disabled{opacity:.6;cursor:default}
#msg{min-height:20px;margin:12px 0 0;color:#f28b82;font-size:13px}
</style>
</head>
<body>
<main>
<h1>40217S Scourge</h1>
<p>Team members only.</p>
<form id="form" autocomplete="on">
<label for="code">Team password</label>
<input id="code" name="password" type="password" autocomplete="current-password" required autofocus>
<button id="go" type="submit">Sign in</button>
<div id="msg" role="alert" aria-live="polite"></div>
</form>
</main>
<script nonce="${nonce}">
(function () {
  var form = document.getElementById('form');
  var input = document.getElementById('code');
  var button = document.getElementById('go');
  var msg = document.getElementById('msg');
  // Where to go after signing in: the page that was asked for, never another site.
  function target() {
    var next = location.pathname === '/login' ? new URLSearchParams(location.search).get('next') : location.pathname + location.search + location.hash;
    if (typeof next !== 'string' || next.charAt(0) !== '/' || next.charAt(1) === '/' || next.charAt(1) === '\\\\') return '/';
    try {
      var u = new URL(next, location.origin);
      if (u.origin !== location.origin || u.pathname === '/login') return '/';
      return u.pathname + u.search + u.hash;
    } catch (e) { return '/'; }
  }
  function go() { location.replace(target()); }
  // A link from another site arrives without the cookie (SameSite=Strict); if a session exists, reload once.
  var bounced = false;
  try { bounced = Date.now() - Number(sessionStorage.getItem('scourge-login-bounce') || 0) < 10000; } catch (e) {}
  if (!bounced) {
    fetch('/session', { credentials: 'same-origin', cache: 'no-store' }).then(function (r) {
      if (!r.ok) return;
      try { sessionStorage.setItem('scourge-login-bounce', String(Date.now())); } catch (e) {}
      go();
    }).catch(function () {});
  }
  form.addEventListener('submit', function (event) {
    event.preventDefault();
    msg.textContent = '';
    button.disabled = true;
    fetch('/login', {
      method: 'POST',
      credentials: 'same-origin',
      headers: { 'Content-Type': 'application/json', 'X-Scourge-Client': 'web-login' },
      body: JSON.stringify({ code: input.value })
    }).then(function (r) {
      if (r.ok) { go(); return; }
      button.disabled = false;
      if (r.status === 401) msg.textContent = 'That password is not right.';
      else if (r.status === 429) msg.textContent = 'Too many tries. Wait a minute, then try again.';
      else msg.textContent = 'Could not sign in right now. Try again.';
      input.select();
    }).catch(function () {
      button.disabled = false;
      msg.textContent = 'Could not reach the server. Check the connection and try again.';
    });
  });
})();
</script>
</body>
</html>
`;
}

function loginPageResponse() {
  const nonce = base64url(crypto.getRandomValues(new Uint8Array(16)));
  return new Response(loginPageHtml(nonce), {
    status: 200,
    headers: {
      "Content-Type": "text/html; charset=utf-8",
      "Cache-Control": "no-store",
      "Content-Security-Policy": `default-src 'none'; script-src 'nonce-${nonce}'; style-src 'nonce-${nonce}'; ` +
        "connect-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'",
      "X-Frame-Options": "DENY",
      "X-Content-Type-Options": "nosniff",
      "Referrer-Policy": "no-referrer",
    },
  });
}

async function handleMap(request, env, url) {
  if (request.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: CORS_HEADERS });
  }
  if (request.method !== "GET") {
    return mapResponse({ ok: false, error: "method not allowed" }, 405);
  }
  // Before lockdown, the old read limit slows guessing the team code. In lockdown no password is checked here
  // (only the session token, which can't be guessed), so the limit is left to /login.
  if (env?.LIMITER_READ && !lockdownOn(env)) {
    const { success, unavailable } = await env.LIMITER_READ.limit({ key: ipKey(request) });
    if (unavailable) return mapResponse(TRY_AGAIN, 503);
    if (!success) return mapResponse({ ok: false, error: "too many tries, try again in a minute" }, 429);
  }
  if (!teamSecret(env) || !env?.MAP) {
    return mapResponse({ ok: false, error: "relay not configured" }, 500);
  }
  const auth = await teamAuth(request, env);
  if (!auth.ok) return mapResponse({ ok: false, error: auth.error }, auth.status);

  const tag = url.searchParams.get("build");
  let simKey = "sim/latest";
  if (tag) simKey = BUILD_TAG.test(tag) ? `sim/${tag}` : null;
  const [sim, recorded, recordedUpdated] = await Promise.all([
    simKey ? env.MAP.get(simKey) : null,
    env.MAP.get("recorded"),
    env.MAP.get("recorded_updated"),
  ]);
  // Both values are JSON by the time they're stored (PUT checks one, sim_export writes the other), so they are joined
  // as text. Parsing megabytes on every read would spend the Worker's CPU limit for nothing.
  const body = `{"ok":true,"sim":${sim ?? "null"},"recorded":${recorded ?? "null"},` +
    `"recorded_updated":${JSON.stringify(recordedUpdated)},"sim_is_latest":${!tag}}`;
  return new Response(body, {
    status: 200,
    headers: { "Content-Type": "application/json", "Cache-Control": "no-store", ...CORS_HEADERS },
  });
}

async function handleRecorded(request, env) {
  if (request.method !== "PUT") {
    return jsonResponse({ ok: false, error: "method not allowed" }, 405);
  }
  if (!env?.INGEST_TOKEN || !env?.MAP) {
    return jsonResponse({ ok: false, error: "relay not configured" }, 500);
  }
  const auth = request.headers.get("Authorization") ?? "";
  if (!auth.startsWith("Bearer ") || !sameSecret(auth.slice("Bearer ".length), env.INGEST_TOKEN)) {
    return jsonResponse({ ok: false, error: "wrong token" }, 401);
  }

  const bodyRead = await readRequestBody(request, MAX_RECORDED_BYTES);
  if (bodyRead.error) return bodyRead.error;
  let payload;
  try {
    payload = JSON.parse(bodyRead.text);
  } catch {
    return jsonResponse({ ok: false, error: "invalid JSON" }, 400);
  }
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
    return jsonResponse({ ok: false, error: "JSON must be an object" }, 400);
  }

  const updated = new Date().toISOString();
  await env.MAP.put("recorded", bodyRead.text);
  await env.MAP.put("recorded_updated", updated);
  return jsonResponse({ ok: true, recorded_updated: updated }, 200);
}

function createIssue(env, fields) {
  return fetch(`https://api.github.com/repos/${REPOSITORY}/issues`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${env.GITHUB_TOKEN}`,
      Accept: "application/vnd.github+json",
      "X-GitHub-Api-Version": "2022-11-28",
      "User-Agent": "40217S-results-relay",
      "Content-Type": "application/json",
    },
    body: JSON.stringify(fields),
  });
}

function plansResponse(payload, status) {
  return new Response(JSON.stringify(payload), {
    status,
    headers: { "Content-Type": "application/json", ...PLAN_CORS_HEADERS },
  });
}

const isCoordinate = (value) => Number.isFinite(value) && Math.abs(value) <= 100;
const roundCoordinate = (value) => Math.round(value * 100) / 100;
const charCount = (text) => [...text].length;
const titleName = (name) => name.replace(/\p{Cc}/gu, "").trim();

// Builds a new plan from the known fields, so nothing else a sender adds reaches the issue. Null means a bad shape.
function cleanPlan(payload) {
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) return null;
  if (payload.schema !== 1 || payload.kind !== PLAN_KIND) return null;
  if (typeof payload.name !== "string" || typeof payload.note !== "string") return null;
  const name = payload.name.trim();
  // A name of only control characters is not empty until the title removes them.
  if (!titleName(name) || charCount(name) > 80 || charCount(payload.note) > 2000) return null;
  if (payload.side !== "L" && payload.side !== "R") return null;
  if (payload.build !== null && (typeof payload.build !== "string" || charCount(payload.build) > 100)) return null;
  if (!Array.isArray(payload.lines) || payload.lines.length < 1 || payload.lines.length > 50) return null;

  let pointCount = 0;
  const lines = [];
  for (const line of payload.lines) {
    const points = line?.points;
    if (!Array.isArray(points) || points.length < 2 || points.length > 500) return null;
    pointCount += points.length;
    if (pointCount > 3000) return null;
    if (!points.every((p) => Array.isArray(p) && p.length === 2 && p.every(isCoordinate))) return null;
    lines.push({ points: points.map((p) => p.map(roundCoordinate)) });
  }
  const actions = cleanActions(payload.actions, lines);
  if (!actions) return null;
  const plan = { schema: 1, kind: PLAN_KIND, name, side: payload.side, note: payload.note, build: payload.build, lines, actions };
  // Absent means the Override field, so only a known value is kept and old plans stay unchanged.
  if (payload.field === "override" || payload.field === "pinnacle") plan.field = payload.field;
  return plan;
}

function lineInches(points) {
  let inches = 0;
  for (let i = 1; i < points.length; i += 1) {
    inches += Math.hypot(points[i][0] - points[i - 1][0], points[i][1] - points[i - 1][1]);
  }
  return inches;
}

// Optional, so a page from before actions still sends. The type is only shape-checked: a new one needs no deploy.
function cleanActions(actions, lines) {
  if (actions === undefined) return [];
  if (!Array.isArray(actions) || actions.length > 200) return null;
  const cleaned = [];
  for (const action of actions) {
    if (!action || typeof action !== "object" || Array.isArray(action)) return null;
    const { type, line, along, at, detail } = action;
    if (typeof type !== "string" || !/^[a-z_]{1,30}$/.test(type)) return null;
    if (!Number.isInteger(line) || line < 1 || line > lines.length) return null;
    if (typeof along !== "number" || !Number.isFinite(along)) return null;
    const rounded = roundCoordinate(along); // checked as stored, so the reader's same check can't refuse what this one let through
    if (rounded < 0 || rounded > lineInches(lines[line - 1].points) + 1) return null;
    if (!Array.isArray(at) || at.length !== 2 || !at.every(isCoordinate)) return null;
    if (typeof detail !== "string" || charCount(detail) > 120) return null;
    cleaned.push({ type, line, along: rounded, at: at.map(roundCoordinate), detail });
  }
  return cleaned;
}

function planIssueBody(plan) {
  let inches = 0;
  for (const { points } of plan.lines) inches += lineInches(points);
  const count = plan.lines.length;
  const acted = plan.actions.length;
  // JSON only holds a backtick inside a string, where \u0060 reads back the same and can't close the fence.
  const json = JSON.stringify(plan).replace(/`/g, "\\u0060");
  const fieldNote = plan.field === "pinnacle" ? " Pinnacle field." : "";
  return `Proposal only, not run on a robot. Side ${plan.side}, ${count} ${count === 1 ? "line" : "lines"}, ` +
    `${acted} ${acted === 1 ? "action" : "actions"}, ${inches.toFixed(1)} in total.${fieldNote}\n\n\`\`\`json\n${json}\n\`\`\`\n`;
}

async function handlePlans(request, env) {
  if (request.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: PLAN_CORS_HEADERS });
  }
  if (request.method !== "POST") {
    return plansResponse({ ok: false, error: "method not allowed" }, 405);
  }
  if (!request.headers.get("X-Scourge-Client")) {
    return plansResponse({ ok: false, error: "missing X-Scourge-Client" }, 403);
  }
  // Before the code check, so this also slows guessing the team code.
  if (env?.LIMITER) {
    const { success, unavailable } = await env.LIMITER.limit({ key: ipKey(request) });
    if (unavailable) return plansResponse(TRY_AGAIN, 503);
    if (!success) return plansResponse({ ok: false, error: "too many sends, try again in a minute" }, 429);
  }
  if (!teamSecret(env) || !env?.GITHUB_TOKEN) {
    return plansResponse({ ok: false, error: "relay not configured" }, 500);
  }
  const auth = await teamAuth(request, env);
  if (!auth.ok) return plansResponse({ ok: false, error: auth.error }, auth.status);

  const bodyRead = await readRequestBody(request, MAX_PLAN_BYTES);
  if (bodyRead.error) return plansResponse({ ok: false, error: "request too large" }, 413);
  let payload;
  try {
    payload = JSON.parse(bodyRead.text);
  } catch {
    return plansResponse({ ok: false, error: "invalid JSON" }, 400);
  }
  const plan = cleanPlan(payload);
  if (!plan) return plansResponse({ ok: false, error: "invalid plan" }, 400);

  const fields = { title: PLAN_TITLE + titleName(plan.name), body: planIssueBody(plan) };
  // GitHub refuses a body this long, so say so here. Plans can't be split the way results are.
  if (fields.body.length > MAX_ISSUE_CHARS) {
    return plansResponse({ ok: false, error: "plan too long for one issue, use fewer points or actions, or shorter details" }, 413);
  }

  let response;
  try {
    response = await createIssue(env, { ...fields, labels: [PLAN_LABEL] });
    // A missing label must never lose the plan: reading plans goes by the title.
    if (response.status === 422) response = await createIssue(env, fields);
  } catch {
    return plansResponse({ ok: false, error: "GitHub unavailable" }, 502);
  }
  if (!response.ok) {
    return plansResponse({ ok: false, error: `GitHub answered ${response.status}` }, 502);
  }
  let created;
  try {
    created = await response.json();
  } catch {
    return plansResponse({ ok: false, error: "GitHub answered with invalid JSON" }, 502);
  }
  if (!Number.isInteger(created?.number)) {
    return plansResponse({ ok: false, error: "GitHub answered with invalid JSON" }, 502);
  }
  return plansResponse({ ok: true, issue: created.number }, 201);
}

// CI sends the predicted routes of the build it just published. They become that build's and the latest prediction.
async function handleSim(request, env, tag) {
  if (request.method !== "PUT") {
    return jsonResponse({ ok: false, error: "method not allowed" }, 405);
  }
  if (!env?.INGEST_TOKEN || !env?.MAP) {
    return jsonResponse({ ok: false, error: "relay not configured" }, 500);
  }
  const auth = request.headers.get("Authorization") ?? "";
  if (!auth.startsWith("Bearer ") || !sameSecret(auth.slice("Bearer ".length), env.INGEST_TOKEN)) {
    return jsonResponse({ ok: false, error: "wrong token" }, 401);
  }
  if (!BUILD_TAG.test(tag)) {
    return jsonResponse({ ok: false, error: "bad build tag" }, 400);
  }
  const bodyRead = await readRequestBody(request, MAX_RECORDED_BYTES);
  if (bodyRead.error) return bodyRead.error;
  let payload;
  try {
    payload = JSON.parse(bodyRead.text);
  } catch {
    return jsonResponse({ ok: false, error: "invalid JSON" }, 400);
  }
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
    return jsonResponse({ ok: false, error: "JSON must be an object" }, 400);
  }
  await env.MAP.put(`sim/${tag}`, bodyRead.text);
  await env.MAP.put("sim/latest", bodyRead.text);
  return jsonResponse({ ok: true, tag }, 200);
}

/* ---------- GitHub reads: release files, build list, manifests, downloads ---------- */

// Everything here goes through api.github.com with the relay's GITHUB_TOKEN, so it keeps working once the
// Uploader repo is private. Only team members reach it (the installer is the one public file).
const ASSET_REPOSITORY = "Whyater/40217S-Uploader";
const GH_API = "https://api.github.com";
// build-925-ad50dc5, or with another robot's name in front: fireball-build-12-abc1234.
const ASSET_TAG = /^(?:(?:chronos|fireball)-)?build-\d{1,9}-[0-9a-f]{7}$/;
// Robot build releases in the build list (the Mac uploader's releases are tagged mac-uploader-<version>).
const ROBOT_RELEASE_TAG = /^(?:(?:chronos|fireball)-)?build-\d+-[0-9a-f]{7,40}$/;
const ASSET_NAMES = new Set([
  "release.json", "hot.package.bin", "cold.package.bin", "project.pros",
  "tester-hot.package.bin", "tester-cold.package.bin", "tester-project.pros",
  "auton-test-hot.package.bin", "drive-test-hot.package.bin", "autopath-hot.package.bin", "cascade-hot.package.bin",
  "first-steps-hot.package.bin", "first-day-hot.package.bin",
]);

// Fireball's builds live in the team's private builds repository (compiled programs only, no source), because anyone
// can download a release of a public one. BUILDS_REPOSITORY in wrangler.toml names it; the relay's GitHub token
// needs Contents read on it. Empty means Fireball's builds are in ASSET_REPOSITORY like everyone's.
const PRIVATE_ROBOT = "Fireball";
const REPOSITORY_NAME = /^[\w-]+\/[\w.-]+$/;
const privateRepository = (env) => (REPOSITORY_NAME.test(env.BUILDS_REPOSITORY ?? "") ? env.BUILDS_REPOSITORY : null);
// Goes by the tag alone, so a build is only ever looked for in one place.
const isPrivateTag = (env, tag) => privateRepository(env) !== null && tag.startsWith(`${PRIVATE_ROBOT.toLowerCase()}-`);
// A private repository that is missing, closed or slow must not hold up the others' list, so its reads get this long.
// A miss is remembered for as long as an answer is.
const PRIVATE_READ_MS = 3000;
const privateRead = async (env, key, read) => JSON.parse(await cachedText(env, `private/${key}`, async () =>
  JSON.stringify(await Promise.race([read(), sleep(PRIVATE_READ_MS).then(() => null)]))));
const repositoryOf = (env, tag) => (isPrivateTag(env, tag) ? privateRepository(env) : ASSET_REPOSITORY);
const ASSET_RETRY_MS = 800;
const MAX_ASSET_BYTES = 8_000_000; // the largest file, a cold package, is about 2.3 MB
const MAX_MAC_ZIP_BYTES = 20_000_000;
const MAX_SCRIPT_BYTES = 2_000_000;
const MAX_JSON_FILE_BYTES = 1_000_000;
const MAX_RELEASES = 1000;
const GH_CACHE_SECONDS = 60;
const MAC_ZIP = "ScourgeUploader-mac.zip";
const UPLOADER_VERSION = /^[0-9][0-9A-Za-z.-]{0,39}$/;
const API_CORS_HEADERS = {
  "Access-Control-Allow-Origin": PAGES_ORIGIN,
  "Access-Control-Allow-Methods": "GET, OPTIONS",
  "Access-Control-Allow-Headers": "X-Scourge-Session",
};
const ASSET_CORS_HEADERS = API_CORS_HEADERS;

const edgeCache = () => (typeof caches !== "undefined" ? caches.default : null);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// One GitHub call. Redirects are followed by hand: the token goes only to api.github.com, never to the
// signed download host a release asset redirects to.
async function ghFetch(env, path, accept) {
  let target = new URL(path, GH_API);
  for (let hop = 0; hop < 4; hop += 1) {
    const headers = { "User-Agent": "scourge-results-relay", Accept: accept };
    if (target.origin === GH_API) {
      headers.Authorization = `Bearer ${env.GITHUB_TOKEN}`;
      headers["X-GitHub-Api-Version"] = "2022-11-28";
    }
    const response = await fetch(target.toString(), { headers, redirect: "manual" });
    const location = response.headers.get("Location");
    if (response.status < 300 || response.status >= 400 || !location) return response;
    target = new URL(location, target);
    if (target.protocol !== "https:") return new Response(null, { status: 502 });
  }
  return new Response(null, { status: 502 });
}

// One retry after a short pause when GitHub says too many requests or has a hiccup.
async function ghFetchRetry(env, path, accept) {
  const first = await ghFetch(env, path, accept);
  if (first.status !== 429 && first.status < 500) return first;
  await sleep(ASSET_RETRY_MS);
  return ghFetch(env, path, accept);
}

// Reads a body up to a limit. Null when it is larger.
async function boundedBytes(response, maxBytes) {
  const length = Number(response.headers.get("Content-Length"));
  if (Number.isFinite(length) && length > maxBytes) return null;
  const bytes = await response.arrayBuffer();
  return bytes.byteLength > maxBytes ? null : bytes;
}

// Short-lived copies of GitHub's small answers (lists, manifests). Kept per isolate, because Cloudflare's
// cache does nothing on a workers.dev address, and in caches.default as well for when the relay has its own
// domain. Only the handlers below read them, each after its own auth check. Keyed by env so tests stay apart.
const memos = new WeakMap();

async function cachedText(env, key, load) {
  let memo = memos.get(env);
  if (!memo) {
    memo = new Map();
    memos.set(env, memo);
  }
  const now = Date.now();
  const hit = memo.get(key);
  if (hit && hit.expires > now) return hit.value;
  const cache = edgeCache();
  const cacheKey = new Request(`https://gh-cache.invalid/${key}`);
  if (cache) {
    const stored = await cache.match(cacheKey).catch(() => undefined);
    if (stored) {
      const value = await stored.text();
      memo.set(key, { expires: now + GH_CACHE_SECONDS * 1000, value });
      return value;
    }
  }
  const value = await load(); // null means GitHub failed: not kept, so the next request asks again
  if (value !== null) {
    memo.set(key, { expires: now + GH_CACHE_SECONDS * 1000, value });
    if (memo.size > 50) memo.delete(memo.keys().next().value);
    if (cache) {
      await cache.put(cacheKey, new Response(value, { headers: { "Cache-Control": `public, max-age=${GH_CACHE_SECONDS}` } })).catch(() => {});
    }
  }
  return value;
}

// A file on main, as bytes. { bytes } or { status: 404 | 502 | 413 }.
async function repoFile(env, path, maxBytes, repository = ASSET_REPOSITORY) {
  let response;
  try {
    response = await ghFetchRetry(env, `/repos/${repository}/contents/${path}?ref=main`, "application/vnd.github.raw");
  } catch {
    return { status: 502 };
  }
  if (response.status === 404) return { status: 404 };
  if (!response.ok) return { status: 502 };
  const bytes = await boundedBytes(response, maxBytes);
  return bytes ? { bytes } : { status: 413 };
}

const repoText = (env, path, maxBytes, repository = ASSET_REPOSITORY) => cachedText(env, `contents/${repository}/${path}`, async () => {
  const file = await repoFile(env, path, maxBytes, repository);
  return file.bytes ? new TextDecoder().decode(file.bytes) : null;
});

// The tag GitHub marks Latest, when it is a robot build. { tag } (tag may be null) or null when GitHub failed.
// Uploaders from before the robot picker put this build on Meteor without asking, so another robot's build that
// was marked Latest by mistake is passed over for Meteor's last published one.
async function latestTag(env) {
  const text = await cachedText(env, "releases/latest", async () => {
    let response;
    try {
      response = await ghFetchRetry(env, `/repos/${ASSET_REPOSITORY}/releases/latest`, "application/vnd.github+json");
    } catch {
      return null;
    }
    if (response.status === 404) return JSON.stringify({ tag: null });
    if (!response.ok) return null;
    try {
      const release = await response.json();
      const tag = release?.tag_name;
      if (typeof tag !== "string" || !ROBOT_RELEASE_TAG.test(tag)) return JSON.stringify({ tag: null });
      if (listedRobot({ tag, notes: release.body, title: release.name }) !== DEFAULT_ROBOT) {
        const releases = await releaseList(env);
        if (!releases) return null;
        return JSON.stringify({ tag: releases.find((r) => r.robot === DEFAULT_ROBOT)?.tag ?? null });
      }
      return JSON.stringify({ tag });
    } catch {
      return null;
    }
  });
  return text === null ? null : JSON.parse(text);
}

// Robot build releases, newest first, without notes. robot is there when the notes say whose build it is.
// Null when GitHub failed.
async function releaseList(env, repository = ASSET_REPOSITORY) {
  const text = await cachedText(env, `releases/${repository}`, async () => {
    const releases = [];
    for (let page = 1; page <= MAX_RELEASES / 100; page += 1) {
      let list;
      try {
        const response = await ghFetchRetry(env, `/repos/${repository}/releases?per_page=100&page=${page}`, "application/vnd.github+json");
        if (!response.ok) return null;
        list = await response.json();
      } catch {
        return null;
      }
      if (!Array.isArray(list)) return null;
      for (const r of list) {
        if (!r || r.draft === true || typeof r.tag_name !== "string" || !ROBOT_RELEASE_TAG.test(r.tag_name)) continue;
        if (repositoryOf(env, r.tag_name) !== repository) continue; // each robot's builds count in their own place only
        const robot = robotOf({ tag: r.tag_name, notes: r.body, title: r.name });
        releases.push({
          tag: r.tag_name,
          name: typeof r.name === "string" && r.name ? r.name.slice(0, 200) : r.tag_name,
          published_at: typeof r.published_at === "string" ? r.published_at : null,
          ...(robot ? { robot } : {}),
        });
      }
      if (list.length < 100) break;
    }
    const time = (r) => (r.published_at ? Date.parse(r.published_at) || 0 : 0);
    releases.sort((a, b) => time(b) - time(a)); // stable, so equal times keep GitHub's order
    return JSON.stringify(releases.slice(0, MAX_RELEASES));
  });
  return text === null ? null : JSON.parse(text);
}

// One release file through the API. { bytes } or { status: 404 | 413 | 502 }.
async function fetchReleaseAsset(env, tag, name, maxBytes) {
  try {
    const release = await ghFetchRetry(env, `/repos/${repositoryOf(env, tag)}/releases/tags/${encodeURIComponent(tag)}`, "application/vnd.github+json");
    if (release.status === 404) return { status: 404 };
    if (!release.ok) return { status: 502 };
    const asset = ((await release.json())?.assets ?? []).find((a) => a && a.name === name);
    if (!asset || !Number.isInteger(asset.id)) return { status: 404 };
    if (Number.isFinite(asset.size) && asset.size > maxBytes) return { status: 413 };
    const response = await ghFetchRetry(env, `/repos/${repositoryOf(env, tag)}/releases/assets/${asset.id}`, "application/octet-stream");
    if (response.status === 404) return { status: 404 };
    if (!response.ok) return { status: 502 };
    const bytes = await boundedBytes(response, maxBytes);
    return bytes ? { bytes } : { status: 413 };
  } catch {
    return { status: 502 };
  }
}

// A release file under its tag never changes, so a copy in Cloudflare's cache answers repeats. The copy is
// stored public (the cache refuses private answers) under a made-up host, and only read after an auth check.
async function cachedReleaseAsset(env, tag, name, maxBytes) {
  const cache = edgeCache();
  // Its own made-up host, so the open (pre-lockdown) /asset path, which reads asset-cache.invalid without any
  // check, can never serve a file this path fetched with the token.
  const cacheKey = new Request(`https://locked-asset-cache.invalid/${tag}/${name}`);
  if (cache) {
    const hit = await cache.match(cacheKey).catch(() => undefined);
    if (hit) return { bytes: await hit.arrayBuffer() };
  }
  const got = await fetchReleaseAsset(env, tag, name, maxBytes);
  if (got.bytes && cache) {
    await cache.put(cacheKey, new Response(got.bytes, { headers: { "Cache-Control": "public, max-age=86400" } })).catch(() => {});
  }
  return got;
}

function assetError(payload, status) {
  return noStoreJson(payload, status, ASSET_CORS_HEADERS);
}

/* Before lockdown: /asset exactly as it was. Releases are public, so no code is needed; the web uploader checks
   every file against the build's own release.json. Removed once lockdown is on for good. */

const OPEN_ASSET_CORS_HEADERS = {
  "Access-Control-Allow-Origin": PAGES_ORIGIN,
  "Access-Control-Allow-Methods": "GET, OPTIONS",
};

function openAssetError(payload, status, cache = "no-store") {
  return new Response(JSON.stringify(payload), {
    status,
    headers: { "Content-Type": "application/json", "Cache-Control": cache, ...OPEN_ASSET_CORS_HEADERS },
  });
}

async function handleAssetOpen(request, url) {
  if (request.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: { ...OPEN_ASSET_CORS_HEADERS, "Access-Control-Max-Age": "86400" } });
  }
  if (request.method !== "GET") return openAssetError({ ok: false, error: "method not allowed" }, 405);
  const tag = url.searchParams.get("tag") ?? "";
  const name = url.searchParams.get("name") ?? "";
  if (!ASSET_TAG.test(tag) || !ASSET_NAMES.has(name)) return openAssetError({ ok: false, error: "bad tag or file name" }, 400);

  // A release file never changes under its tag, so a copy kept in Cloudflare's cache answers repeat
  // downloads without asking GitHub again (GitHub rate-limits anonymous downloads from shared IPs).
  const cacheKey = new Request(`https://asset-cache.invalid/${tag}/${name}`);
  const cache = edgeCache();
  if (cache) {
    const hit = await cache.match(cacheKey).catch(() => undefined);
    if (hit) return hit;
  }

  const source = `https://github.com/${ASSET_REPOSITORY}/releases/download/${tag}/${name}`;
  let upstream;
  try {
    upstream = await fetchAssetOnce(source);
    // One retry after a short pause when GitHub says too many requests or has a hiccup.
    if (upstream.status === 429 || upstream.status >= 500) {
      await sleep(ASSET_RETRY_MS);
      upstream = await fetchAssetOnce(source);
    }
    // No token fallback here: this path answers anyone, so it only ever makes anonymous public downloads.
  } catch {
    return openAssetError({ ok: false, error: "GitHub did not answer" }, 502);
  }
  // A missing build or file stays missing for a while; a short cache keeps retries cheap.
  if (upstream.status === 404) return openAssetError({ ok: false, error: "no such file" }, 404, "public, max-age=60");
  if (!upstream.ok) return openAssetError({ ok: false, error: `GitHub answered ${upstream.status}` }, 502);
  const length = Number(upstream.headers.get("Content-Length"));
  if (Number.isFinite(length) && length > MAX_ASSET_BYTES) return openAssetError({ ok: false, error: "file too large" }, 502);
  const bytes = await upstream.arrayBuffer();
  if (bytes.byteLength > MAX_ASSET_BYTES) return openAssetError({ ok: false, error: "file too large" }, 502);
  // Release files rarely change, and the uploader hash-checks each one, so a stale copy can fail but never slip in.
  const response = new Response(bytes, {
    status: 200,
    headers: { "Content-Type": "application/octet-stream", "Cache-Control": "public, max-age=86400", ...OPEN_ASSET_CORS_HEADERS },
  });
  if (cache) await cache.put(cacheKey, response.clone()).catch(() => {});
  return response;
}

function fetchAssetOnce(source) {
  return fetch(source, { headers: { "User-Agent": "scourge-results-relay" }, redirect: "follow" });
}


const fileError = (status) => (status === 404
  ? { error: "no such file", status: 404 }
  : status === 413 ? { error: "file too large", status: 502 } : { error: "GitHub did not answer", status: 502 });

async function handleAsset(request, url, env) {
  if (request.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: { ...ASSET_CORS_HEADERS, "Access-Control-Max-Age": "86400" } });
  }
  if (request.method !== "GET") return assetError({ ok: false, error: "method not allowed" }, 405);
  const auth = await teamAuth(request, env);
  if (!auth.ok) return assetError({ ok: false, error: auth.error }, auth.status);
  if (!env.GITHUB_TOKEN) return assetError({ ok: false, error: "relay not configured" }, 500);
  const asked = url.searchParams.get("tag") ?? "";
  const name = url.searchParams.get("name") ?? "";
  if ((asked !== "latest" && !ASSET_TAG.test(asked)) || !ASSET_NAMES.has(name)) {
    return assetError({ ok: false, error: "bad tag or file name" }, 400);
  }
  let tag = asked;
  if (asked === "latest") {
    const latest = await latestTag(env);
    if (!latest) return assetError({ ok: false, error: "GitHub did not answer" }, 502);
    if (!latest.tag || !ASSET_TAG.test(latest.tag)) return assetError({ ok: false, error: "no latest build" }, 404);
    tag = latest.tag;
  }
  const got = await cachedReleaseAsset(env, tag, name, MAX_ASSET_BYTES);
  if (!got.bytes) {
    const { error, status } = fileError(got.status);
    return assetError({ ok: false, error }, status);
  }
  // Private: browsers may keep it, shared caches may not. "latest" can change, so it is checked every time.
  return new Response(got.bytes, {
    status: 200,
    headers: {
      "Content-Type": "application/octet-stream",
      "Cache-Control": asked === "latest" ? "private, no-cache" : "private, max-age=86400",
      "X-Build-Tag": tag,
      ...ASSET_CORS_HEADERS,
    },
  });
}

function parsedOrNull(text) {
  try {
    return text === null ? null : JSON.parse(text);
  } catch {
    return null;
  }
}

// The private repository's full builds join the list. Only that robot's tags, so it can't speak for another.
function withPrivateFull(env, main, extra) {
  if (!Array.isArray(main?.builds) || !Array.isArray(extra?.builds)) return main;
  const mine = extra.builds.filter((b) => typeof b?.tag === "string" && isPrivateTag(env, b.tag));
  return { ...main, builds: [...main.builds, ...mine] };
}

async function handleBuilds(request, env) {
  if (request.method === "OPTIONS") return new Response(null, { status: 204, headers: API_CORS_HEADERS });
  if (request.method !== "GET") return noStoreJson({ ok: false, error: "method not allowed" }, 405, API_CORS_HEADERS);
  const auth = await teamAuth(request, env);
  if (!auth.ok) return noStoreJson({ ok: false, error: auth.error }, auth.status, API_CORS_HEADERS);
  if (!env.GITHUB_TOKEN) return noStoreJson({ ok: false, error: "relay not configured" }, 500, API_CORS_HEADERS);
  const own = privateRepository(env);
  const [open, latest, fullText, closed, closedFullText] = await Promise.all([
    releaseList(env), latestTag(env), repoText(env, "full-builds.json", MAX_JSON_FILE_BYTES),
    own ? privateRead(env, "releases", () => releaseList(env, own)) : [],
    own ? privateRead(env, "full", () => repoText(env, "full-builds.json", MAX_JSON_FILE_BYTES, own)) : null,
  ]);
  if (!open) return noStoreJson({ ok: false, error: "GitHub did not answer" }, 502, API_CORS_HEADERS);
  // The private repository not answering (not made yet, no access) never costs the other robots their list.
  const time = (r) => (r.published_at ? Date.parse(r.published_at) || 0 : 0);
  const releases = closed?.length ? [...open, ...closed].sort((a, b) => time(b) - time(a)) : open;
  const fullBuilds = withPrivateFull(env, parsedOrNull(fullText), parsedOrNull(closedFullText));
  // Without this the apps would take "could not be read" for "nothing is published yet".
  const unreachable = closed ? {} : { unreachable: [PRIVATE_ROBOT] };
  return noStoreJson({ ok: true, latest: latest?.tag ?? null, releases, full_builds: fullBuilds, ...unreachable }, 200, API_CORS_HEADERS);
}

const MANIFEST_FILES = { windows: "uploader.json", mac: "mac-uploader.json" };

// { version, sha256 } from the app's manifest on main, or null.
async function readManifest(env, app) {
  const text = await repoText(env, MANIFEST_FILES[app], MAX_JSON_FILE_BYTES);
  if (text === null) return null;
  try {
    const { version, sha256 } = JSON.parse(text) ?? {};
    if (typeof version !== "string" || !UPLOADER_VERSION.test(version)) return null;
    if (typeof sha256 !== "string" || !/^[0-9a-f]{64}$/.test(sha256)) return null;
    return { version, sha256 };
  } catch {
    return null;
  }
}

async function handleManifest(request, url, env) {
  if (request.method === "OPTIONS") return new Response(null, { status: 204, headers: API_CORS_HEADERS });
  if (request.method !== "GET") return noStoreJson({ ok: false, error: "method not allowed" }, 405, API_CORS_HEADERS);
  const auth = await teamAuth(request, env);
  if (!auth.ok) return noStoreJson({ ok: false, error: auth.error }, auth.status, API_CORS_HEADERS);
  if (!env.GITHUB_TOKEN) return noStoreJson({ ok: false, error: "relay not configured" }, 500, API_CORS_HEADERS);
  const app = url.searchParams.get("app");
  if (!Object.hasOwn(MANIFEST_FILES, app ?? "")) return noStoreJson({ ok: false, error: "app must be windows or mac" }, 400, API_CORS_HEADERS);
  const manifest = await readManifest(env, app);
  if (!manifest) return noStoreJson({ ok: false, error: "manifest unreadable" }, 502, API_CORS_HEADERS);
  return noStoreJson({ ok: true, ...manifest, download: `/download?app=${app}` }, 200, API_CORS_HEADERS);
}

async function sha256Hex(bytes) {
  return [...new Uint8Array(await crypto.subtle.digest("SHA-256", bytes))].map((b) => b.toString(16).padStart(2, "0")).join("");
}

async function handleDownload(request, url, env) {
  if (request.method !== "GET") return noStoreJson({ ok: false, error: "method not allowed" }, 405);
  const auth = await teamAuth(request, env);
  if (!auth.ok) return noStoreJson({ ok: false, error: auth.error }, auth.status);
  if (!env.GITHUB_TOKEN) return noStoreJson({ ok: false, error: "relay not configured" }, 500);
  const app = url.searchParams.get("app");
  if (!Object.hasOwn(MANIFEST_FILES, app ?? "")) return noStoreJson({ ok: false, error: "app must be windows or mac" }, 400);
  const manifest = await readManifest(env, app);
  if (!manifest) return noStoreJson({ ok: false, error: "manifest unreadable" }, 502);

  let got;
  let filename;
  let type;
  if (app === "windows") {
    filename = "ScourgeUploader.ps1";
    type = "application/octet-stream";
    // Kept by hash, and only when the bytes match the manifest, so the cache can't serve a mismatched script.
    const cache = edgeCache();
    const cacheKey = new Request(`https://download-cache.invalid/windows/${manifest.sha256}`);
    const hit = cache ? await cache.match(cacheKey).catch(() => undefined) : undefined;
    if (hit) {
      got = { bytes: await hit.arrayBuffer() };
    } else {
      got = await repoFile(env, filename, MAX_SCRIPT_BYTES);
      if (got.bytes && cache && (await sha256Hex(got.bytes)) === manifest.sha256) {
        await cache.put(cacheKey, new Response(got.bytes, { headers: { "Cache-Control": "public, max-age=86400" } })).catch(() => {});
      }
    }
  } else {
    filename = MAC_ZIP;
    type = "application/zip";
    got = await cachedReleaseAsset(env, `mac-uploader-${manifest.version}`, MAC_ZIP, MAX_MAC_ZIP_BYTES);
  }
  if (!got.bytes) {
    const { error, status } = fileError(got.status);
    return noStoreJson({ ok: false, error }, status);
  }
  return new Response(got.bytes, {
    status: 200,
    headers: {
      "Content-Type": type,
      "Content-Disposition": `attachment; filename="${filename}"`,
      "Cache-Control": "private, no-store",
      "X-Content-Type-Options": "nosniff",
    },
  });
}

// Public: the teammate installer. It holds no secret and asks for the team password itself.
async function handleInstallScript(request, env) {
  if (request.method !== "GET" && request.method !== "HEAD") return noStoreJson({ ok: false, error: "method not allowed" }, 405);
  if (env?.LIMITER_READ) {
    const { success, unavailable } = await env.LIMITER_READ.limit({ key: clientIp(request) });
    if (unavailable) return noStoreJson(TRY_AGAIN, 503);
    if (!success) return noStoreJson({ ok: false, error: "too many tries, try again in a minute" }, 429);
  }
  if (!env?.GITHUB_TOKEN) return noStoreJson({ ok: false, error: "relay not configured" }, 500);
  const text = await repoText(env, "install.ps1", MAX_SCRIPT_BYTES);
  if (text === null) return noStoreJson({ ok: false, error: "GitHub did not answer" }, 502);
  return new Response(request.method === "HEAD" ? null : text, {
    status: 200,
    headers: { "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-cache", "X-Content-Type-Options": "nosniff" },
  });
}

/* ---------- the hosted web app ---------- */

// Exactly these files are served without signing in: the partner page and what it needs to draw.
const PUBLIC_FILES = new Set([
  "/partner.html", "/partner.js", "/partnerdata.js", "/mapdata.js", "/map.html", "/styles.css", "/manifest.webmanifest",
]);
const PUBLIC_PREFIX = "/icons/";

// The decoded path, or null for anything never served: the web tests, web/package.json, hidden files, dot
// segments, empty segments and backslashes (checked after decoding, so %2F and %5C tricks fail too).
function staticPath(url) {
  let path;
  try {
    path = decodeURIComponent(url.pathname);
  } catch {
    return null;
  }
  // One decode only: a path that still has a % in it (a double-encoded %252e, say) is refused, not decoded again.
  if (path.includes("%") || /[\\\0]/.test(path) || /\/\.|\/\//.test(path)) return null;
  const lower = path.toLowerCase();
  if (lower === "/package.json" || lower === "/test" || lower.startsWith("/test/") || lower.includes("node_modules")) return null;
  return path;
}

const isPublicFile = (path) => PUBLIC_FILES.has(path) || (path.startsWith(PUBLIC_PREFIX) && path.length > PUBLIC_PREFIX.length);

function wantsHtml(request, path) {
  return (request.headers.get("Accept") ?? "").includes("text/html") || path.endsWith(".html") || path.endsWith("/");
}

// Asks web/ for the decoded path that was checked, never the raw one, so the check and the fetch see the same path.
function fetchFromAssets(request, env, url, path) {
  const target = new URL(url.origin);
  target.pathname = path.endsWith("/") ? `${path}index.html` : path;
  return env.ASSETS.fetch(new Request(target.toString(), { method: request.method, headers: request.headers }));
}

async function handleStatic(request, env, url) {
  if (!env?.ASSETS) return jsonResponse({ ok: false, error: "not found" }, 404);
  const path = staticPath(url);
  if (path === null) return jsonResponse({ ok: false, error: "not found" }, 404);
  const reading = request.method === "GET" || request.method === "HEAD";
  if (path === "/partner") return Response.redirect(new URL(`/partner.html${url.search}`, url.origin).toString(), 302);
  if (isPublicFile(path)) {
    if (!reading) return jsonResponse({ ok: false, error: "method not allowed" }, 405);
    return fetchFromAssets(request, env, url, path);
  }
  const auth = await teamAuth(request, env);
  if (!auth.ok) {
    if (auth.status === 401 && reading && wantsHtml(request, path)) return loginPageResponse();
    return noStoreJson({ ok: false, error: auth.status === 401 ? "sign in first" : auth.error }, auth.status);
  }
  if (!reading) return jsonResponse({ ok: false, error: "method not allowed" }, 405);
  const upstream = await fetchFromAssets(request, env, url, path);
  const response = new Response(upstream.body, upstream);
  const html = (response.headers.get("Content-Type") ?? "").includes("text/html") || path.endsWith(".html") || path.endsWith("/");
  response.headers.set("Cache-Control", html ? "no-store" : "private, no-cache");
  response.headers.set("X-Content-Type-Options", "nosniff");
  return response;
}

/* ---------- the practice page ---------- */

// The practice tab's page. It is private: it is never in web/ or anywhere else in this repository, only in the MAP
// namespace. Only a team session opens it. A partner password is not looked at here, so it opens nothing.
// Every page is kept under its own fingerprint, and one small record says which is showing and which was before it:
// { sha256, bytes, updated, previous: { sha256, bytes, updated } | null }. Going back only rewrites the record.
const PRACTICE_RECORD = "practice/current";
const practiceKey = (sha256) => `practice/page/${sha256}`;
const MAX_PRACTICE_BYTES = 20_000_000; // KV takes 25 MiB
const SHA256_HEX = /^[0-9a-f]{64}$/;
// The page is one file with everything in it. These rules let it run and let it reach nothing: no address to load
// from or send to, and only this site may frame it.
const PRACTICE_CSP = "default-src 'none'; script-src 'unsafe-inline' 'wasm-unsafe-eval' data: blob:; worker-src blob:; " +
  "style-src 'unsafe-inline'; font-src data: blob:; img-src data: blob:; media-src data: blob:; connect-src data: blob:; " +
  "base-uri 'none'; form-action 'none'; frame-ancestors 'self'";

const plainEtag = (value) => value.trim().replace(/^W\//, "");

async function handlePractice(request, env) {
  if (request.method === "POST" && request.headers.has("X-Practice-Signature")) return handlePracticeChange(request, env);
  const auth = await teamAuth(request, env);
  if (!auth.ok) return noStoreJson({ ok: false, error: auth.error }, auth.status);
  if (request.method !== "GET" && request.method !== "HEAD") return noStoreJson({ ok: false, error: "method not allowed" }, 405);
  if (!env?.MAP) return noStoreJson({ ok: false, error: "relay not configured" }, 500);
  const record = await env.MAP.get(PRACTICE_RECORD, "json");
  if (!SHA256_HEX.test(record?.sha256 ?? "")) return noStoreJson({ ok: false, error: "not published" }, 404);
  const headers = {
    "Content-Type": "text/html; charset=utf-8",
    // Kept only by the app's own service worker (sw.js), which deletes it at sign-out; never by the browser's cache.
    "Cache-Control": "no-store",
    "Content-Security-Policy": PRACTICE_CSP,
    "Cross-Origin-Resource-Policy": "same-origin",
    "Permissions-Policy": "gamepad=(self), fullscreen=(self), screen-wake-lock=(self)",
    "Referrer-Policy": "no-referrer",
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "SAMEORIGIN",
    "X-Robots-Tag": "noindex, nofollow",
    ETag: `"${record.sha256}"`,
  };
  const updated = new Date(record.updated ?? NaN);
  if (!Number.isNaN(updated.getTime())) headers["Last-Modified"] = updated.toUTCString();
  const known = (request.headers.get("If-None-Match") ?? "").split(",").some((tag) => plainEtag(tag) === headers.ETag);
  if (known || request.method === "HEAD") return new Response(null, { status: known ? 304 : 200, headers });
  // As a stream, so a page of several megabytes costs the Worker no memory or time.
  const page = await env.MAP.get(practiceKey(record.sha256), "stream");
  if (!page) return noStoreJson(TRY_AGAIN, 503); // the record can show up somewhere a moment before the page does
  return new Response(page, { status: 200, headers });
}

// Changing the page (relay/practice.mjs). A request has to be signed with the private half of this key, which is on
// the team's own computer and never here; this public half can only check. A team session or any other token changes
// nothing. The signature covers what to do, the time and the page's fingerprint, and is good for five minutes. Sent a
// second time in those minutes, a request asks for what is already so.
const PRACTICE_PUBLIC_KEY = "a51ef7cc0dfe577d09676c106f2badc208458b9112d3acdc86b2342693b4c5d0";
const PRACTICE_SIGNATURE_SECONDS = 300;

function fromHex(text, length) {
  if (text.length !== length * 2 || !/^[0-9a-f]+$/.test(text)) return null;
  return Uint8Array.from({ length }, (_, i) => parseInt(text.slice(2 * i, 2 * i + 2), 16));
}

async function practiceSigned(request, env, action, sha256) {
  const time = request.headers.get("X-Practice-Time") ?? "";
  if (!/^\d{10}$/.test(time) || Math.abs(Date.now() / 1000 - Number(time)) > PRACTICE_SIGNATURE_SECONDS) return false;
  const raw = fromHex(env.PRACTICE_PUBLIC_KEY || PRACTICE_PUBLIC_KEY, 32);
  const signature = fromHex(request.headers.get("X-Practice-Signature") ?? "", 64);
  if (!raw || !signature) return false;
  const key = await crypto.subtle.importKey("raw", raw, { name: "Ed25519" }, false, ["verify"]);
  return crypto.subtle.verify({ name: "Ed25519" }, key, signature, new TextEncoder().encode(`scourge-practice-v1\n${action}\n${time}\n${sha256}`));
}

async function handlePracticeChange(request, env) {
  const action = request.headers.get("X-Practice-Action") ?? "";
  const sha256 = request.headers.get("X-Practice-Sha256") ?? "";
  // Checked before anything is read, so a stranger can't make the Worker take in megabytes.
  if (!(await practiceSigned(request, env, action, sha256))) return noStoreJson({ ok: false, error: "not signed" }, 401);
  if (!env?.MAP) return noStoreJson({ ok: false, error: "relay not configured" }, 500);
  const record = await env.MAP.get(PRACTICE_RECORD, "json");
  const answer = (now) => noStoreJson({ ok: true, current: now }, 200);
  if (action === "status") return answer(record);
  if (action === "off") {
    // Nothing shows until the next publish. The pages stay in the store, where only this route can reach them.
    await env.MAP.delete(PRACTICE_RECORD);
    return answer(null);
  }
  if (!SHA256_HEX.test(sha256)) return noStoreJson({ ok: false, error: "bad fingerprint" }, 400);
  if (action === "back") {
    if (record?.sha256 === sha256) return answer(record);
    if (record?.previous?.sha256 !== sha256) return noStoreJson({ ok: false, error: "that is not the page before this one" }, 409);
    const { previous, ...leaving } = record;
    const next = { ...previous, previous: leaving };
    await env.MAP.put(PRACTICE_RECORD, JSON.stringify(next));
    return answer(next);
  }
  if (action !== "publish") return noStoreJson({ ok: false, error: "unknown action" }, 400);
  if (Number(request.headers.get("Content-Length") ?? 0) > MAX_PRACTICE_BYTES) return noStoreJson({ ok: false, error: "request too large" }, 413);
  const bytes = await request.arrayBuffer();
  if (bytes.byteLength > MAX_PRACTICE_BYTES) return noStoreJson({ ok: false, error: "request too large" }, 413);
  if ((await sha256Hex(bytes)) !== sha256) return noStoreJson({ ok: false, error: "the page is not the one that was signed" }, 400);
  if (record?.sha256 === sha256) return answer(record);
  // The page first, then the record that points to it.
  await env.MAP.put(practiceKey(sha256), bytes);
  const { previous: dropped, ...leaving } = record ?? {};
  const next = { sha256, bytes: bytes.byteLength, updated: new Date().toISOString(), previous: record ? leaving : null };
  await env.MAP.put(PRACTICE_RECORD, JSON.stringify(next));
  if (dropped && dropped.sha256 !== sha256) await env.MAP.delete(practiceKey(dropped.sha256));
  return answer(next);
}

/* ---------- alliance partners ---------- */

function corsJson(payload, status, cors) {
  return new Response(JSON.stringify(payload), {
    status,
    headers: { "Content-Type": "application/json", "Cache-Control": "no-store", ...cors },
  });
}
const partnersResponse = (payload, status) => corsJson(payload, status, PARTNERS_CORS_HEADERS);
const partnerResponse = (payload, status) => corsJson(payload, status, PARTNER_CORS_HEADERS);

// Codes are compared trimmed and in lower case, so "Archive " and "archive" are the same password.
const normalCode = (code) => (typeof code === "string" ? code.trim().toLowerCase() : "");
// Invisible formatting characters (zero-width spaces, direction marks and overrides, the byte order mark) could make
// two names look the same or flip the text around them, so they go with the control characters.
const cleanTeamName = (name) => (typeof name === "string"
  ? name.replace(/[\p{Cc}\u200b-\u200f\u202a-\u202e\u2066-\u2069\ufeff]/gu, "").replace(/\s+/g, " ").trim()
  : "");

// The stored list, or an empty one when it is missing or not the shape this code writes.
async function loadPartners(env) {
  let parsed = null;
  try {
    parsed = JSON.parse((await env.MAP.get(PARTNERS_KEY)) ?? "null");
  } catch {
    return [];
  }
  if (!parsed || parsed.version !== 1 || !Array.isArray(parsed.teams)) return [];
  return parsed.teams.filter((t) => t && typeof t.name === "string" && typeof t.code === "string" && t.code &&
    typeof t.build === "string" && typeof t.added === "string").slice(0, MAX_PARTNERS)
    .map(({ name, code, build, added, routes }) => ({ name, code, build, added, routes: storedRoutes(routes) }));
}

// No list means a team saved before lists existed: the default. Anything else that isn't a list sees nothing.
function storedRoutes(routes) {
  if (routes === undefined) return [...DEFAULT_PARTNER_ROUTES];
  if (!Array.isArray(routes)) return [];
  return [...new Set(routes.filter((id) => typeof id === "string" && ROUTE_ID.test(id)))].slice(0, MAX_PARTNER_ROUTES);
}

// A sent list of route ids, or null when it is not one. Ids the latest build doesn't have are fine: a later
// build may have them.
function sentRoutes(routes) {
  if (!Array.isArray(routes) || routes.length > MAX_PARTNER_ROUTES) return null;
  if (!routes.every((id) => typeof id === "string" && ROUTE_ID.test(id))) return null;
  return [...new Set(routes)];
}

const cleanRouteName = (name) => (typeof name === "string"
  ? [...name.replace(/[\p{Cc}\u200b-\u200f\u202a-\u202e\u2066-\u2069\ufeff]/gu, "").replace(/\s+/g, " ").trim()]
    .slice(0, ROUTE_NAME_MAX).join("").trim()
  : "");

// Every route in the newest prediction, for the owner's checkboxes. Empty when nothing usable is stored.
async function routeChoices(env) {
  let sim;
  try {
    sim = JSON.parse((await env.MAP.get("sim/latest")) ?? "null");
  } catch {
    return [];
  }
  if (!sim || !Array.isArray(sim.routes)) return [];
  const seen = new Set();
  const choices = [];
  for (const route of sim.routes) {
    if (!route || typeof route.id !== "string" || !ROUTE_ID.test(route.id) || seen.has(route.id)) continue;
    seen.add(route.id);
    choices.push({ id: route.id, name: cleanRouteName(route.name) || route.id });
    if (choices.length >= MAX_ROUTE_CHOICES) break;
  }
  return choices;
}

function savePartners(env, teams) {
  return env.MAP.put(PARTNERS_KEY, JSON.stringify({ version: 1, teams }));
}

// Checks one add or update. Returns { team } or { error }.
async function cleanPartner(payload, env, teams) {
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) return { error: "JSON must be an object" };
  const name = cleanTeamName(payload.name);
  if (!name || charCount(name) > PARTNER_NAME_MAX) return { error: `team name must be 1 to ${PARTNER_NAME_MAX} characters` };
  const code = normalCode(payload.code);
  const same = (t) => t.name.toLowerCase() === name.toLowerCase();
  // Before lockdown, resending a team's unchanged password is fine even when it is shorter than today's minimum.
  // In lockdown a short one no longer opens anything, so it has to be replaced.
  const unchanged = !lockdownOn(env) && teams.some((t) => same(t) && t.code === code);
  if ((charCount(code) < PARTNER_CODE_MIN && !unchanged) || charCount(code) > PARTNER_CODE_MAX) {
    return { error: `password must be ${PARTNER_CODE_MIN} to ${PARTNER_CODE_MAX} characters` };
  }
  // It travels in a header, which only carries plain characters.
  if (!/^[\x20-\x7e]+$/.test(code)) return { error: "password can only use plain letters, numbers and symbols" };
  // A partner password can never be one that opens anything else. Every secret is compared, on hashes and with
  // no early exit, and the answer never says which one matched, so this can't be used to test password guesses.
  if (await matchesSecret(code, [env.TEAM_CODE, env.INGEST_TOKEN, env.UPLOADER_PASSWORD])) {
    return { error: "choose a different password" };
  }
  // Nor the team's own name, or the name with a few characters added ("ironlions1"): too easy to guess.
  const bareName = name.toLowerCase().replace(/[^a-z0-9]/g, "");
  const bareCode = code.replace(/[^a-z0-9]/g, "");
  if (bareName && bareCode.includes(bareName) && bareCode.length <= bareName.length + 4) {
    return { error: "choose a different password" };
  }
  if (teams.some((t) => !same(t) && t.code === code)) return { error: "another team already has that password" };
  const build = payload.build;
  if (build !== "latest") {
    if (typeof build !== "string" || !RELEASE_TAG.test(build)) return { error: "build must be a release tag or latest" };
    if ((await env.MAP.get(`sim/${build}`)) === null) return { error: "that build has no stored prediction" };
  }
  if (payload.routes === undefined) return { team: { name, code, build } };
  const routes = sentRoutes(payload.routes);
  if (!routes) return { error: `routes must be a list of up to ${MAX_PARTNER_ROUTES} route ids` };
  return { team: { name, code, build, routes } };
}

async function handlePartners(request, env, url) {
  if (request.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: PARTNERS_CORS_HEADERS });
  }
  if (!["GET", "POST", "DELETE"].includes(request.method)) {
    return partnersResponse({ ok: false, error: "method not allowed" }, 405);
  }
  // Before the code check, so this also slows guessing the team code. Changes get the stricter limit.
  // In lockdown reads need only the session token; changes still get the send limit, before anything is
  // compared, so a stolen token can't try passwords against the secrets at server speed.
  const locked = lockdownOn(env);
  const limiter = locked ? (request.method === "GET" ? null : env?.LIMITER) : request.method === "GET" ? env?.LIMITER_READ : env?.LIMITER;
  if (limiter) {
    const key = locked ? `partners:${ipKey(request)}` : request.headers.get("CF-Connecting-IP") || "unknown";
    const { success, unavailable } = await limiter.limit({ key });
    if (unavailable) return partnersResponse(TRY_AGAIN, 503);
    if (!success) return partnersResponse({ ok: false, error: "too many tries, try again in a minute" }, 429);
  }
  if (!teamSecret(env) || !env?.MAP) {
    return partnersResponse({ ok: false, error: "relay not configured" }, 500);
  }
  const auth = await teamAuth(request, env);
  if (!auth.ok) return partnersResponse({ ok: false, error: auth.error }, auth.status);

  const teams = await loadPartners(env);
  if (request.method === "GET") {
    // In lockdown a password shorter than today's minimum no longer opens /partner/map: flag it for the owner.
    const listed = locked ? teams.map((t) => (charCount(t.code) < PARTNER_CODE_MIN ? { ...t, needs_new_password: true } : t)) : teams;
    return partnersResponse({ ok: true, teams: listed, route_choices: await routeChoices(env) }, 200);
  }

  if (request.method === "DELETE") {
    const name = cleanTeamName(url.searchParams.get("name"));
    const kept = teams.filter((t) => t.name.toLowerCase() !== name.toLowerCase());
    if (!name || kept.length === teams.length) return partnersResponse({ ok: false, error: "no team by that name" }, 404);
    await savePartners(env, kept);
    return partnersResponse({ ok: true, teams: kept }, 200);
  }

  const bodyRead = await readRequestBody(request, MAX_PARTNER_BODY);
  if (bodyRead.error) return partnersResponse({ ok: false, error: "request too large" }, 413);
  let payload;
  try {
    payload = JSON.parse(bodyRead.text);
  } catch {
    return partnersResponse({ ok: false, error: "invalid JSON" }, 400);
  }
  const checked = await cleanPartner(payload, env, teams);
  if (checked.error) return partnersResponse({ ok: false, error: checked.error }, 400);
  const { team } = checked;
  const index = teams.findIndex((t) => t.name.toLowerCase() === team.name.toLowerCase());
  if (index < 0 && teams.length >= MAX_PARTNERS) {
    return partnersResponse({ ok: false, error: `the list holds up to ${MAX_PARTNERS} teams, remove one first` }, 400);
  }
  // An update keeps when the team was first added, and its routes unless new ones were sent.
  const routes = team.routes ?? (index < 0 ? [...DEFAULT_PARTNER_ROUTES] : teams[index].routes);
  const saved = { ...team, routes, added: index < 0 ? new Date().toISOString() : teams[index].added };
  const next = index < 0 ? [...teams, saved] : teams.map((t, i) => (i === index ? saved : t));
  await savePartners(env, next);
  return partnersResponse({ ok: true, teams: next }, index < 0 ? 201 : 200);
}

async function digest(text) {
  return new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text)));
}

// Which team this code belongs to, or null. Every stored code is checked, with no early exit, and hashes are
// compared so every comparison takes the same time whatever the codes' lengths.
async function matchesSecret(code, secrets) {
  const mine = await digest(code);
  let difference = 1;
  for (const secret of secrets) {
    const theirs = await digest(typeof secret === "string" && secret ? normalCode(secret) : "\u0000unset");
    let diff = 0;
    for (let i = 0; i < mine.length; i += 1) diff |= mine[i] ^ theirs[i];
    difference &= diff === 0 ? 0 : 1;
  }
  return difference === 0;
}

async function matchPartner(given, teams) {
  const mine = await digest(normalCode(given));
  let found = null;
  for (const team of teams) {
    const theirs = await digest(team.code);
    let difference = 0;
    for (let i = 0; i < mine.length; i += 1) difference |= mine[i] ^ theirs[i];
    if (difference === 0 && found === null) found = team;
  }
  return found;
}

const isFiniteNumber = (v) => typeof v === "number" && Number.isFinite(v);
const numberOrNull = (v) => (isFiniteNumber(v) ? v : null);

// One route the team may see, rebuilt from the fields the map draws. Anything else on it (slot, label, plans,
// recorded data) is dropped. Null when the team may not see it or it is not the expected shape.
function cleanPartnerRoute(route, allowed) {
  if (!route || typeof route !== "object" || Array.isArray(route)) return null;
  if (typeof route.id !== "string" || !ROUTE_ID.test(route.id) || !allowed.has(route.id)) return null;
  // An id ending in -L or -R names its side, and a route that says otherwise is not trusted.
  const fromId = /-([LR])$/.exec(route.id)?.[1] ?? null;
  if (fromId && route.side !== undefined && route.side !== fromId) return null;
  const side = fromId ?? (route.side === "L" || route.side === "R" ? route.side : null);
  // Only routes on the Override field: a Pinnacle (RECF) route drawn on it would be wrong. Skills routes are on
  // the Override field and are marked "skills" by sim_export.py, so they pass.
  if (route.field !== undefined && route.field !== "override" && route.field !== "skills") return null;
  if (!Array.isArray(route.samples) || route.samples.length < 2 || route.samples.length > MAX_ROUTE_SAMPLES) return null;
  if (route.events !== undefined && (!Array.isArray(route.events) || route.events.length > MAX_ROUTE_EVENTS)) return null;
  const samples = [];
  for (const s of route.samples) {
    if (!s || !isFiniteNumber(s.t) || !isFiniteNumber(s.x) || !isFiniteNumber(s.y)) return null;
    samples.push({ t: s.t, x: s.x, y: s.y, h: isFiniteNumber(s.h) ? s.h : 0 });
  }
  const events = [];
  for (const e of route.events ?? []) {
    if (!e || !isFiniteNumber(e.t)) return null;
    events.push({
      t: e.t, step: Number.isInteger(e.step) ? e.step : null,
      type: typeof e.type === "string" && /^[a-z_]{1,30}$/.test(e.type) ? e.type : "",
      tx: numberOrNull(e.tx), ty: numberOrNull(e.ty), th: numberOrNull(e.th),
      x: numberOrNull(e.x), y: numberOrNull(e.y), h: numberOrNull(e.h), ok: e.ok === true,
    });
  }
  const total = isFiniteNumber(route.total_ms) && route.total_ms > 0 ? route.total_ms : null;
  return { id: route.id, name: cleanRouteName(route.name) || route.id, side, total_ms: total, samples, events };
}

// What a partner may see of a stored prediction. Fails closed: anything unreadable gives no routes, never the blob.
function partnerView(text, tag, allowedIds = []) {
  const allowed = new Set(allowedIds);
  const empty = { tag: null, build: null, generated: null, routes: [] };
  if (typeof text !== "string") return empty;
  let sim;
  try {
    sim = JSON.parse(text);
  } catch {
    return empty;
  }
  if (!sim || typeof sim !== "object" || Array.isArray(sim) || !Array.isArray(sim.routes)) return empty;
  if (sim.schema !== undefined && sim.schema !== 1) return empty;
  const seen = new Set();
  const routes = [];
  for (const route of sim.routes) {
    const clean = cleanPartnerRoute(route, allowed);
    if (clean && !seen.has(clean.id)) {
      seen.add(clean.id);
      routes.push(clean);
    }
  }
  if (!routes.length) return empty;
  return {
    tag: typeof sim.tag === "string" && RELEASE_TAG.test(sim.tag) ? sim.tag : tag,
    build: Number.isInteger(sim.build) && sim.build >= 0 && sim.build < 10_000_000 ? sim.build : null,
    generated: typeof sim.generated === "string" && !Number.isNaN(Date.parse(sim.generated)) ? new Date(sim.generated).toISOString() : null,
    routes,
  };
}

async function handlePartnerMap(request, env) {
  if (request.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: PARTNER_CORS_HEADERS });
  }
  if (request.method !== "GET") {
    return partnerResponse({ ok: false, error: "method not allowed" }, 405);
  }
  // Every attempt counts, before the compare (about 30 per minute per address). In lockdown the key is
  // partner:<ip>, so it never shares a count with anything else.
  if (env?.LIMITER_READ) {
    const ip = request.headers.get("CF-Connecting-IP") || "unknown";
    const { success, unavailable } = await env.LIMITER_READ.limit({ key: lockdownOn(env) ? `partner:${ipKey(request)}` : ip });
    if (unavailable) return partnerResponse(TRY_AGAIN, 503);
    if (!success) return partnerResponse({ ok: false, error: "too many tries, try again in a minute" }, 429);
  }
  if (!env?.MAP) {
    return partnerResponse({ ok: false, error: "relay not configured" }, 500);
  }
  const team = await matchPartner(request.headers.get("X-Partner-Code") ?? "", await loadPartners(env));
  // In lockdown a stored password shorter than today's minimum opens nothing until the owner replaces it.
  if (!team || (lockdownOn(env) && charCount(team.code) < PARTNER_CODE_MIN)) {
    return partnerResponse({ ok: false, error: "wrong password" }, 401);
  }

  const pinned = team.build !== "latest" && RELEASE_TAG.test(team.build) ? team.build : null;
  if (team.build !== "latest" && !pinned) return partnerResponse({ ok: true, team: team.name, ...partnerView(null, null) }, 200);
  const text = await env.MAP.get(pinned ? `sim/${pinned}` : "sim/latest");
  return partnerResponse({ ok: true, team: team.name, ...partnerView(text, pinned, team.routes) }, 200);
}

// The web uploader posts results from the Pages origin, so every answer here carries the CORS headers and the
// browser can read the error. Laptop uploaders send no Origin and see the same answers as before.
function resultsResponse(payload, status) {
  return new Response(JSON.stringify(payload), {
    status,
    headers: { "Content-Type": "application/json", ...RESULTS_CORS_HEADERS },
  });
}

async function handleResults(request, env) {
  if (request.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: RESULTS_CORS_HEADERS });
  }
  if (request.method !== "POST") {
    return resultsResponse({ ok: false, error: "method not allowed" }, 405);
  }
  if (!request.headers.get("X-Scourge-Client")) {
    return resultsResponse({ ok: false, error: "missing X-Scourge-Client" }, 403);
  }
  // The client is public, so anyone can call this. A per-address limit keeps a spammer to a
  // trickle of issues; a whole team sending from one school address stays far under it.
  if (env?.LIMITER) {
    const { success, unavailable } = await env.LIMITER.limit({ key: ipKey(request) });
    if (unavailable) return resultsResponse(TRY_AGAIN, 503);
    if (!success) return resultsResponse({ ok: false, error: "too many sends, try again in a minute" }, 429);
  }
  if (!env?.GITHUB_TOKEN) {
    return resultsResponse({ ok: false, error: "relay not configured" }, 500);
  }
  // In lockdown only someone with the password can send. Before it, anyone can, as before.
  const locked = lockdownOn(env);
  if (locked) {
    const auth = await teamAuth(request, env);
    if (!auth.ok) return resultsResponse({ ok: false, error: auth.error }, auth.status);
  }

  const bodyRead = await readRequestBody(request);
  if (bodyRead.error) return resultsResponse({ ok: false, error: "request too large" }, 413);

  let payload;
  try {
    payload = JSON.parse(bodyRead.text);
  } catch {
    return resultsResponse({ ok: false, error: "invalid JSON" }, 400);
  }

  if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
    return resultsResponse({ ok: false, error: "JSON must be an object" }, 400);
  }
  const simulated = locked && typeof payload.title === "string" && PRACTICE_TITLE.test(payload.title);
  if (!simulated && (typeof payload.title !== "string" || !/^Robot data \d{4}-\d{2}-\d{2}$/.test(payload.title))) {
    return resultsResponse({ ok: false, error: "invalid title" }, 400);
  }
  if (typeof payload.body !== "string") {
    return resultsResponse({ ok: false, error: "body must be a string" }, 400);
  }
  if (payload.body.length > MAX_BODY_CHARS) {
    return resultsResponse({ ok: false, error: "body too large" }, 413);
  }

  const firstBreak = payload.body.search(/\r?\n/);
  if (firstBreak < 0) {
    return resultsResponse({ ok: false, error: "body needs a header and data" }, 400);
  }
  const lineEnding = payload.body[firstBreak] === "\r" ? "\r\n" : "\n";
  const header = payload.body.slice(0, firstBreak);
  if (!header.startsWith("Uploader ") || header.length > 300 || header.includes("SIMULATED") !== simulated) {
    return resultsResponse({ ok: false, error: "invalid body header" }, 400);
  }
  const afterHeader = payload.body.slice(firstBreak + lineEnding.length);
  if (!afterHeader.startsWith(lineEnding)) {
    return resultsResponse({ ok: false, error: "body needs a blank line after header" }, 400);
  }
  const data = afterHeader.slice(lineEnding.length);
  if (!splitDataLines(data).some((line) => line.replace(/\r?\n$/, "").length > 0)) {
    return resultsResponse({ ok: false, error: "body needs data" }, 400);
  }

  let issues = [{ titleSuffix: "", body: payload.body }];
  if (payload.body.length > MAX_ISSUE_CHARS) {
    issues = makeParts(header, data, lineEnding) ?? [];
    if (issues.length === 0) {
      return resultsResponse({ ok: false, error: "body cannot be split into issue-sized parts" }, 413);
    }
  }

  // Only the relay sets the label: a sender can only earn it with the team code, and a wrong code still files.
  // In lockdown every send got past the password, so every send is labelled.
  const onMap = !simulated && (locked || (Boolean(env.TEAM_CODE) && sameSecret(request.headers.get("X-Team-Code"), env.TEAM_CODE)));
  const labels = simulated ? { labels: [SIMULATED_LABEL] } : onMap ? { labels: [TEAM_LABEL] } : {};

  const numbers = [];
  let allLabelled = onMap;
  for (const issue of issues) {
    const fields = { title: payload.title + issue.titleSuffix, body: issue.body };
    let response;
    try {
      response = await createIssue(env, { ...fields, ...labels });
      // A label problem must never lose the results: file them unlabelled, and say they won't reach the map.
      if (labels.labels && response.status === 422) {
        allLabelled = false;
        response = await createIssue(env, fields);
      }
    } catch {
      return resultsResponse({ ok: false, error: "GitHub unavailable", issues: numbers }, 502);
    }
    if (!response.ok) {
      return resultsResponse({ ok: false, error: `GitHub answered ${response.status}`, issues: numbers }, 502);
    }
    let created;
    try {
      created = await response.json();
    } catch {
      return resultsResponse({ ok: false, error: "GitHub answered with invalid JSON", issues: numbers }, 502);
    }
    if (!Number.isInteger(created?.number)) {
      return resultsResponse({ ok: false, error: "GitHub answered with invalid JSON", issues: numbers }, 502);
    }
    if (!created.labels?.some((label) => label?.name === TEAM_LABEL)) allLabelled = false;
    numbers.push(created.number);
  }

  return resultsResponse({ ok: true, issues: numbers, on_map: allLabelled }, 201);
}

// The routes added with the lockdown. Before UPLOADER_PASSWORD is set they answer 503.
const LOCKDOWN_ROUTES = new Set(["/login", "/logout", "/session", "/builds", "/manifest", "/download", "/install.ps1", "/practice"]);

async function route(request, env, url) {
  const path = url.pathname;
  // CI's ingest routes keep working; everything else waits until lockdown is fully set up.
  if ((lockdownOn(env) || lockdownRequired(env)) && !lockdownConfigured(env) && path !== "/map/recorded" && !path.startsWith("/map/sim/")) {
    return noStoreJson({ ok: false, error: "not configured" }, 500);
  }
  if (path === "/map") return handleMap(request, env, url);
  if (path === "/partners") return handlePartners(request, env, url);
  if (path === "/partner/map") return handlePartnerMap(request, env);
  if (path === "/map/recorded") return handleRecorded(request, env);
  if (path.startsWith("/map/sim/")) {
    let tag;
    try {
      tag = decodeURIComponent(path.slice("/map/sim/".length));
    } catch {
      return jsonResponse({ ok: false, error: "bad build tag" }, 400);
    }
    return handleSim(request, env, tag);
  }
  if (path === "/plans") return handlePlans(request, env);
  if (path === "/results") return handleResults(request, env);
  const locked = lockdownOn(env);
  if (path === "/asset") return locked ? handleAsset(request, url, env) : handleAssetOpen(request, url);
  if (LOCKDOWN_ROUTES.has(path)) {
    if (!locked) return notSetUp();
    if (path === "/login") {
      if (request.method === "GET" || request.method === "HEAD") return loginPageResponse();
      if (request.method === "POST") return handleLogin(request, env);
      return noStoreJson({ ok: false, error: "method not allowed" }, 405);
    }
    if (path === "/logout") return request.method === "POST" ? handleLogout() : noStoreJson({ ok: false, error: "method not allowed" }, 405);
    if (path === "/session") return handleSession(request, env);
    if (path === "/builds") return handleBuilds(request, env);
    if (path === "/manifest") return handleManifest(request, url, env);
    if (path === "/download") return handleDownload(request, url, env);
    if (path === "/practice") return handlePractice(request, env);
    return handleInstallScript(request, env);
  }
  // The hosted web app. Without the assets binding (an older deploy) there is nothing here, as before.
  if (!env?.ASSETS) return jsonResponse({ ok: false, error: "not found" }, 404);
  if (!locked) return notSetUp((request.headers.get("Accept") ?? "").includes("text/html"));
  return handleStatic(request, env, url);
}

// CORS: the Worker's own origin and the old Pages address (for the move over). A same-origin call needs none;
// this only makes the answer name the right origin when a browser sends one.
function withOwnOrigin(request, url, response) {
  const origin = request.headers.get("Origin");
  if (origin !== url.origin || !response.headers.has("Access-Control-Allow-Origin")) return response;
  const copy = new Response(response.body, response);
  copy.headers.set("Access-Control-Allow-Origin", origin);
  copy.headers.append("Vary", "Origin");
  return copy;
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    return withOwnOrigin(request, url, await route(request, withLimiters(env), url));
  },
};
