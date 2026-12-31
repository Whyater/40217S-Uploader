import assert from "node:assert/strict";
import { createHash, generateKeyPairSync, sign } from "node:crypto";
import test from "node:test";
import worker from "../src/index.js";

// Throwaway test passwords.
const PASSWORD = "uploader-pass-77";
const TEAM_CODE = "code-1234";
const ORIGIN = "https://relay.example";
const REPO_API = "https://api.github.com/repos/Whyater/40217S-Uploader";

function fakeKv(values = {}) {
  const store = new Map(Object.entries(values));
  return { store, get: async (key) => store.get(key) ?? null, put: async (key, value) => { store.set(key, value); } };
}

// What web/ would hold. The binding answers like Workers static assets with html_handling = "none".
const WEB_FILES = {
  "/index.html": ["<!doctype html><title>app</title>", "text/html"],
  "/app.js": ["export const app = 1;", "text/javascript"],
  "/partner.html": ["<!doctype html><title>partner</title>", "text/html"],
  "/partner.js": ["export const p = 1;", "text/javascript"],
  "/partnerdata.js": ["export const d = 1;", "text/javascript"],
  "/mapdata.js": ["export const m = 1;", "text/javascript"],
  "/mapcloud.js": ["export const c = 1;", "text/javascript"],
  "/map.html": ["<!doctype html><title>map</title>", "text/html"],
  "/styles.css": ["body{}", "text/css"],
  "/manifest.webmanifest": ["{}", "application/manifest+json"],
  "/icons/icon-192.png": ["png", "image/png"],
  "/test/builds.test.mjs": ["test file", "text/javascript"],
  "/package.json": ["{}", "application/json"],
};

function fakeAssets() {
  const calls = [];
  return {
    calls,
    fetch: async (req) => {
      const path = new URL(req.url).pathname;
      calls.push(path);
      const file = WEB_FILES[decodeURIComponent(path)];
      if (!file) return new Response("not found", { status: 404 });
      return new Response(file[0], { status: 200, headers: { "Content-Type": file[1], ETag: '"x"' } });
    },
  };
}

function simBlob() {
  const samples = Array.from({ length: 5 }, (_, i) => ({ t: i * 100, x: i, y: -60 + i, h: 0 }));
  return JSON.stringify({
    schema: 1, tag: "build-71-def5678", build: 71, commit: "def5678", generated: "2026-11-09T20:37:44Z", assumptions: "calibrated",
    routes: [
      { id: "awp-L", slot: null, name: "AWP", side: "L", total_ms: 13050, samples, events: [] },
      { id: "awp-R", slot: null, name: "AWP", side: "R", total_ms: 13050, samples, events: [] },
      { id: "skills", slot: "skills", name: `  Skills ${"x".repeat(80)}`, side: "L", field: "skills", label: "S", plans: [1], total_ms: 52800, samples, events: [] },
      { id: "recf", slot: "recf", name: "RECF", side: "R", field: "pinnacle", total_ms: 8100, samples, events: [] },
    ],
  });
}

// A rate limit binding that always lets the request through.
const openLimiter = () => ({ limit: async () => ({ success: true }) });

// A stand-in RATE_DO namespace that hands each hit to the fake limiter named in the object's name
// ("LIMITER_LOGIN|login:1.2.3.4" goes to env.LIMITER_LOGIN with key "login:1.2.3.4"), looked up at call time.
// So the tests below see exactly the names and keys the Durable Object path uses. The RateLimiter class
// itself is tested in ratelimit.test.js.
function viaFakeLimiters(env) {
  return {
    idFromName: (name) => name,
    get: (id) => ({
      hit: async () => {
        const bar = id.indexOf("|");
        return env[id.slice(0, bar)].limit({ key: id.slice(bar + 1) });
      },
    }),
  };
}

function lockedEnv(extra = {}) {
  const env = {
    UPLOADER_PASSWORD: PASSWORD, TEAM_CODE, INGEST_TOKEN: "ingest-1234", GITHUB_TOKEN: "gh-token",
    LIMITER: openLimiter(), LIMITER_READ: openLimiter(), LIMITER_LOGIN: openLimiter(), LIMITER_LOGIN_ALL: openLimiter(),
    MAP: fakeKv({ "sim/latest": simBlob(), recorded: '{"sessions":[{"id":"run-1"}]}' }), ASSETS: fakeAssets(),
  };
  env.RATE_DO = viaFakeLimiters(env);
  return Object.assign(env, extra);
}

function call(path, { method = "GET", headers = {}, body } = {}) {
  return new Request(ORIGIN + path, { method, headers, body });
}

async function withFetch(stub, action) {
  const original = globalThis.fetch;
  globalThis.fetch = stub;
  try {
    return await action();
  } finally {
    globalThis.fetch = original;
  }
}

async function login(env, code = PASSWORD) {
  const response = await worker.fetch(call("/login", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ code }) }), env);
  const setCookie = response.headers.get("Set-Cookie") ?? "";
  return { response, cookie: setCookie.split(";")[0] };
}

// The contract's cookie, built independently of the worker's code. The key mixes in INGEST_TOKEN when it is set.
async function contractCookie(password, exp, ingest = "ingest-1234") {
  const text = ingest ? `scourge-session-v1:${ingest}:${password}` : `scourge-session-v1:${password}`;
  const raw = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  const key = await crypto.subtle.importKey("raw", raw, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const sig = Buffer.from(await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(`v1.${exp}`))).toString("base64url");
  return `scourge_session=v1.${exp}.${sig}`;
}

// A session token as POST /login hands it out, for the X-Scourge-Session header.
const authed = { "X-Scourge-Session": (await contractCookie(PASSWORD, Math.floor(Date.now() / 1000) + 3600)).split("=")[1] };

const NEW_ROUTES = ["/login", "/logout", "/session", "/builds", "/manifest?app=windows", "/download?app=windows", "/install.ps1", "/practice"];

/* ---------- switch off: old behavior, new surfaces 503 ---------- */

test("without UPLOADER_PASSWORD every new route answers 503 not set up", async () => {
  for (const empty of [undefined, ""]) {
    const env = { ...lockedEnv(), UPLOADER_PASSWORD: empty };
    let github = 0;
    await withFetch(async () => { github += 1; return new Response("{}"); }, async () => {
      for (const path of NEW_ROUTES) {
        for (const method of ["GET", "POST"]) {
          const response = await worker.fetch(call(path, { method, headers: { "X-Team-Code": TEAM_CODE } }), env);
          assert.equal(response.status, 503, `${method} ${path}`);
          assert.deepEqual(await response.json(), { ok: false, error: "not set up" });
        }
      }
    });
    assert.equal(github, 0);
  }
});

test("without UPLOADER_PASSWORD every static path answers 503 and nothing is served", async () => {
  const env = { ...lockedEnv(), UPLOADER_PASSWORD: undefined };
  for (const path of ["/", "/index.html", "/app.js", "/partner.html", "/styles.css", "/icons/icon-192.png", "/nothing"]) {
    const page = await worker.fetch(call(path, { headers: { Accept: "text/html" } }), env);
    assert.equal(page.status, 503, path);
    assert.match(page.headers.get("Content-Type"), /text\/html/);
    const file = await worker.fetch(call(path, { headers: { "X-Team-Code": TEAM_CODE } }), env);
    assert.equal(file.status, 503, path);
    assert.deepEqual(await file.json(), { ok: false, error: "not set up" });
  }
  assert.deepEqual(env.ASSETS.calls, []);
});

test("without UPLOADER_PASSWORD a session cookie opens nothing, and TEAM_CODE still works on /map", async () => {
  const env = { ...lockedEnv(), UPLOADER_PASSWORD: undefined };
  const exp = Math.floor(Date.now() / 1000) + 3600;
  for (const secret of [TEAM_CODE, PASSWORD]) {
    const cookie = await contractCookie(secret, exp, null);
    assert.equal((await worker.fetch(call("/map", { headers: { Cookie: cookie } }), env)).status, 401);
  }
  assert.equal((await worker.fetch(call("/map", { headers: { "X-Team-Code": TEAM_CODE } }), env)).status, 200);
});

/* ---------- login, cookie, logout ---------- */

test("login with the password returns a 30 day token, also set as an HttpOnly Secure Strict cookie", async () => {
  const env = lockedEnv();
  const { response, cookie } = await login(env);
  assert.equal(response.status, 200);
  const body = await response.json();
  assert.deepEqual(Object.keys(body).sort(), ["expires", "ok", "session"]);
  assert.equal(`scourge_session=${body.session}`, cookie, "the JSON token and the cookie are the same token");
  assert.equal(body.expires, Number(body.session.split(".")[1]));
  const setCookie = response.headers.get("Set-Cookie");
  assert.match(setCookie, /^scourge_session=v1\.\d+\.[A-Za-z0-9_-]{43}; /);
  for (const part of ["Max-Age=2592000", "Path=/", "HttpOnly", "Secure", "SameSite=Strict"]) assert.ok(setCookie.includes(part), part);
  const exp = Number(cookie.split(".")[1]);
  const expected = Math.floor(Date.now() / 1000) + 30 * 24 * 3600;
  assert.ok(Math.abs(exp - expected) <= 2, "expires in 30 days");
  const session = await worker.fetch(call("/session", { headers: { Cookie: `other=1; ${cookie}` } }), env);
  assert.equal(session.status, 200);
  assert.deepEqual(await session.json(), { ok: true, expires: exp });
  assert.equal(cookie, await contractCookie(PASSWORD, exp), "the cookie is exactly the contract's HMAC");
});

test("login with a wrong password, the old team code, or a bad body is refused", async () => {
  const env = lockedEnv();
  for (const code of ["nope", TEAM_CODE, "", `${PASSWORD} `, PASSWORD.toUpperCase()]) {
    const { response } = await login(env, code);
    assert.equal(response.status, 401, code);
    assert.equal(response.headers.get("Set-Cookie"), null);
    assert.deepEqual(await response.json(), { ok: false, error: "wrong password" });
  }
  const notJson = await worker.fetch(call("/login", { method: "POST", body: "{" }), env);
  assert.equal(notJson.status, 400);
  const numeric = await worker.fetch(call("/login", { method: "POST", body: JSON.stringify({ code: 7 }) }), env);
  assert.equal(numeric.status, 401);
  const big = await worker.fetch(call("/login", { method: "POST", body: JSON.stringify({ code: "x".repeat(3000) }) }), env);
  assert.equal(big.status, 413);
});

// A stand-in for a rate limit binding: `limit` per 60 s per key, counting every call like the real one.
function failLimiter(limit = 10) {
  const counts = new Map();
  return {
    counts,
    limit: async ({ key }) => {
      counts.set(key, (counts.get(key) ?? 0) + 1);
      return { success: counts.get(key) <= limit };
    },
  };
}

const loginFrom = (env, code, ip = "203.0.113.9") => worker.fetch(call("/login", {
  method: "POST", headers: { "CF-Connecting-IP": ip }, body: JSON.stringify({ code }),
}), env);

test("every /login attempt counts before the compare: right ones too, and the 11th gets 429 even when right", async () => {
  const env = lockedEnv({ LIMITER_LOGIN: failLimiter() });
  for (let i = 0; i < 5; i += 1) assert.equal((await loginFrom(env, PASSWORD)).status, 200, `right ${i}`);
  for (let i = 0; i < 5; i += 1) assert.equal((await loginFrom(env, `guess-${i}`)).status, 401, `guess ${i}`);
  assert.equal(env.LIMITER_LOGIN.counts.get("login:203.0.113.9"), 10, "right and wrong passwords both count");
  const right = await loginFrom(env, PASSWORD);
  assert.equal(right.status, 429);
  assert.deepEqual(await right.json(), { ok: false, error: "too many tries" });
  assert.equal(right.headers.get("Set-Cookie"), null);
  assert.equal((await loginFrom(env, PASSWORD, "203.0.113.10")).status, 200, "another address is not affected");
});

test("an over-limit login never touches the body, not even through a clone", async () => {
  const events = [];
  // Records every way the worker could read the body: the body stream, the read methods, and clone().
  class Watched extends Request {
    get body() { events.push("body"); return super.body; }
    arrayBuffer() { events.push("arrayBuffer"); return super.arrayBuffer(); }
    text() { events.push("text"); return super.text(); }
    json() { events.push("json"); return super.json(); }
    blob() { events.push("blob"); return super.blob(); }
    formData() { events.push("formData"); return super.formData(); }
    bytes() { events.push("bytes"); return super.bytes(); }
    clone() { events.push("clone"); return super.clone(); }
  }
  const req = new Watched(`${ORIGIN}/login`, { method: "POST", body: JSON.stringify({ code: PASSWORD }) });
  const env = lockedEnv({ LIMITER_LOGIN: { limit: async () => { events.push("limit"); return { success: false }; } } });
  const response = await worker.fetch(req, env);
  assert.equal(response.status, 429);
  assert.deepEqual(events, ["limit"]);
  // The same watcher sees a read when the limit allows it, so it would catch one before the limit too.
  events.length = 0;
  const allowed = lockedEnv({ LIMITER_LOGIN: { limit: async () => { events.push("limit"); return { success: true }; } } });
  await worker.fetch(new Watched(`${ORIGIN}/login`, { method: "POST", body: JSON.stringify({ code: PASSWORD }) }), allowed);
  assert.equal(events[0], "limit");
  assert.ok(events.length > 1, "a read after the limit is recorded");
});
test("a session token is never rate limited, however many requests", async () => {
  const calls = [];
  const limiter = { limit: async ({ key }) => { calls.push(key); return { success: false }; } };
  const env = lockedEnv({ LIMITER_LOGIN: limiter, LIMITER: limiter, LIMITER_READ: limiter });
  for (let i = 0; i < 60; i += 1) {
    assert.equal((await worker.fetch(call("/session", { headers: authed }), env)).status, 200);
    assert.equal((await worker.fetch(call("/app.js", { headers: authed }), env)).status, 200);
    assert.equal((await worker.fetch(call("/map", { headers: authed }), env)).status, 200);
  }
  assert.deepEqual(calls, []);
});

test("before lockdown the login limiter is never used and the old limits stay", async () => {
  const env = lockedEnv({ LIMITER_LOGIN: failLimiter(0), UPLOADER_PASSWORD: undefined });
  for (let i = 0; i < 5; i += 1) assert.equal((await worker.fetch(call("/map", { headers: { "X-Team-Code": "wrong" } }), env)).status, 401);
  assert.equal(env.LIMITER_LOGIN.counts.size, 0);
  const reads = [];
  env.LIMITER_READ = { limit: async ({ key }) => { reads.push(key); return { success: true }; } };
  await worker.fetch(call("/map", { headers: { "X-Team-Code": TEAM_CODE, "CF-Connecting-IP": "192.0.2.1" } }), env);
  await worker.fetch(call("/partner/map", { headers: { "X-Partner-Code": "whatever", "CF-Connecting-IP": "192.0.2.1" } }), env);
  assert.deepEqual(reads, ["192.0.2.1", "192.0.2.1"], "the old keys, unchanged");
});

test("a tampered, expired, too-long-lived or malformed cookie is refused", async () => {
  const env = lockedEnv();
  const { cookie } = await login(env);
  const now = Math.floor(Date.now() / 1000);
  const flipped = cookie.slice(0, -1) + (cookie.endsWith("A") ? "B" : "A");
  const otherExp = cookie.replace(/v1\.(\d+)\./, (_m, exp) => `v1.${Number(exp) - 1}.`);
  const cases = [
    flipped, otherExp,
    await contractCookie(PASSWORD, now - 1),
    await contractCookie(PASSWORD, now + 400 * 24 * 3600),
    await contractCookie(TEAM_CODE, now + 3600),
    "scourge_session=", "scourge_session=v1..abc", "scourge_session=v2.1.x", `scourge_session=${"a".repeat(5000)}`,
    cookie.replace("scourge_session", "scourge_sessionx"),
  ];
  for (const bad of cases) {
    const response = await worker.fetch(call("/session", { headers: { Cookie: bad } }), env);
    assert.equal(response.status, 401, bad.slice(0, 60));
  }
});

test("changing UPLOADER_PASSWORD or INGEST_TOKEN signs everyone out", async () => {
  const env = lockedEnv();
  const { cookie } = await login(env);
  assert.equal((await worker.fetch(call("/session", { headers: { Cookie: cookie } }), env)).status, 200);
  const changed = { ...env, UPLOADER_PASSWORD: "a-new-password" };
  assert.equal((await worker.fetch(call("/session", { headers: { Cookie: cookie } }), changed)).status, 401);
  const ingestChanged = { ...env, INGEST_TOKEN: "ingest-5678" };
  assert.equal((await worker.fetch(call("/session", { headers: { Cookie: cookie } }), ingestChanged)).status, 401,
    "the key also comes from INGEST_TOKEN");
  const exp = Math.floor(Date.now() / 1000) + 3600;
  assert.equal((await worker.fetch(call("/session", { headers: { Cookie: await contractCookie(PASSWORD, exp, null) } }), env)).status, 401,
    "a cookie keyed by the password alone is refused while INGEST_TOKEN is set");
  const teamCodeChanged = { ...env, TEAM_CODE: "something-else" };
  assert.equal((await worker.fetch(call("/session", { headers: { Cookie: cookie } }), teamCodeChanged)).status, 200,
    "TEAM_CODE plays no part in lockdown");
});

test("logout clears the cookie", async () => {
  const response = await worker.fetch(call("/logout", { method: "POST" }), lockedEnv());
  assert.equal(response.status, 204);
  assert.match(response.headers.get("Set-Cookie"), /^scourge_session=; Max-Age=0; Path=\/; HttpOnly; Secure; SameSite=Strict$/);
});

test("the X-Scourge-Session token works on its own; X-Team-Code is refused everywhere, even with the password", async () => {
  const env = lockedEnv();
  const { response } = await login(env);
  const { session, expires } = await response.json();
  const reply = await worker.fetch(call("/session", { headers: { "X-Scourge-Session": session } }), env);
  assert.equal(reply.status, 200);
  assert.deepEqual(await reply.json(), { ok: true, expires });
  for (const code of [PASSWORD, TEAM_CODE]) {
    for (const path of ["/session", "/map", "/partners", "/builds", "/asset?tag=latest&name=release.json", "/app.js", "/manifest?app=mac"]) {
      const answer = await worker.fetch(call(path, { headers: { "X-Team-Code": code } }), env);
      assert.equal(answer.status, 401, `${path} ${code}`);
    }
  }
  const results = await worker.fetch(call("/results", {
    method: "POST", headers: { "X-Team-Code": PASSWORD, "X-Scourge-Client": "x" },
    body: JSON.stringify({ title: "Robot data 2026-10-26", body: "Uploader x\n\nrow" }),
  }), env);
  assert.equal(results.status, 401);
  for (const bad of ["", "v1.1.x", session.slice(0, -1) + (session.endsWith("A") ? "B" : "A"), `${session}x`]) {
    assert.equal((await worker.fetch(call("/session", { headers: { "X-Scourge-Session": bad } }), env)).status, 401, bad);
  }
  const changed = { ...env, UPLOADER_PASSWORD: "a-new-password" };
  assert.equal((await worker.fetch(call("/session", { headers: { "X-Scourge-Session": session } }), changed)).status, 401);
});

/* ---------- configuration, IPv6, partner oracle ---------- */

test("lockdown with anything missing, or a password under 12 characters, answers 500 everywhere and never opens", async () => {
  const broken = [
    { INGEST_TOKEN: undefined }, { INGEST_TOKEN: "" }, { RATE_DO: undefined }, { RATE_DO: null }, { UPLOADER_PASSWORD: "elevenchars" },
    { UPLOADER_PASSWORD: "abc def ghi jk" }, { UPLOADER_PASSWORD: " leading-space-pass" }, { UPLOADER_PASSWORD: "trailing-space-pass " },
    { UPLOADER_PASSWORD: "aaaabbbbccccdddd" }, { UPLOADER_PASSWORD: "pässwort-lang-genug" }, { UPLOADER_PASSWORD: "tab\tseparated-pass" },
  ];
  const paths = [
    ["POST", "/login"], ["GET", "/login"], ["GET", "/session"], ["GET", "/builds"], ["GET", "/manifest?app=mac"], ["GET", "/download?app=mac"],
    ["GET", "/install.ps1"], ["GET", "/"], ["GET", "/app.js"], ["GET", "/partner.html"], ["GET", "/map"], ["GET", "/partners"],
    ["POST", "/partners"], ["GET", "/partner/map"], ["POST", "/results"], ["POST", "/plans"], ["GET", "/asset?tag=latest&name=release.json"],
  ];
  for (const change of broken) {
    const env = { ...lockedEnv(), ...change };
    const password = env.UPLOADER_PASSWORD;
    const token = (await contractCookie(password, Math.floor(Date.now() / 1000) + 3600, env.INGEST_TOKEN || "ingest-1234")).split("=")[1];
    let github = 0;
    await withFetch(async () => { github += 1; return new Response("{}"); }, async () => {
      for (const [method, path] of paths) {
        const response = await worker.fetch(call(path, {
          method, body: method === "POST" ? JSON.stringify({ code: password }) : undefined,
          headers: { "X-Scourge-Session": token, "X-Scourge-Client": "x", "X-Partner-Code": "archive-pass", "X-Team-Code": password },
        }), env);
        assert.equal(response.status, 500, `${JSON.stringify(change)} ${method} ${path}`);
        assert.deepEqual(await response.json(), { ok: false, error: "not configured" });
        assert.equal(response.headers.get("Set-Cookie"), null);
      }
    });
    assert.equal(github, 0);
    assert.deepEqual(env.ASSETS.calls, []);
  }
  const ingestOnly = { ...lockedEnv(), RATE_DO: undefined };
  const put = await worker.fetch(call("/map/sim/build-1-aaaaaaa", { method: "PUT", headers: { Authorization: "Bearer ingest-1234" }, body: "{}" }), ingestOnly);
  assert.equal(put.status, 200, "CI's ingest routes keep working");
  for (const good of ["twelve-chars", "a b c d e f g h i j k l", "abcdefgh1234"]) {
    const ok = await worker.fetch(call("/login"), { ...lockedEnv(), UPLOADER_PASSWORD: good });
    assert.equal(ok.status, 200, `${good}: 12 non-space characters, 8 different ones, is enough`);
  }
});

function keyRecorder() {
  const keys = [];
  return { keys, limit: async ({ key }) => { keys.push(key); return { success: true }; } };
}

test("rate limit keys use the /64 for IPv6 and the whole address for IPv4", async () => {
  const cases = [
    ["2001:db8:1:2:3:4:5:6", "2001:db8:1:2::/64", "2001:db8:1::/48"],
    ["2001:0DB8:0001:0002:ffff:ffff:ffff:ffff", "2001:db8:1:2::/64", "2001:db8:1::/48"],
    ["2001:db8:1:2::9", "2001:db8:1:2::/64", "2001:db8:1::/48"],
    ["2001:db8::1", "2001:db8:0:0::/64", "2001:db8:0::/48"],
    ["::1", "0:0:0:0::/64", "0:0:0::/48"],
    ["::ffff:192.0.2.1", "0:0:0:0::/64", "0:0:0::/48"],
    ["fe80::1%eth0", "fe80:0:0:0::/64", "fe80:0:0::/48"],
    ["203.0.113.9", "203.0.113.9", null],
  ];
  for (const [ip, key, key48] of cases) {
    const env = lockedEnv({ LIMITER_LOGIN: keyRecorder(), LIMITER_LOGIN_ALL: keyRecorder(), LIMITER_READ: keyRecorder(), LIMITER: keyRecorder() });
    await worker.fetch(call("/login", { method: "POST", headers: { "CF-Connecting-IP": ip }, body: "{}" }), env);
    await worker.fetch(call("/partner/map", { headers: { "CF-Connecting-IP": ip, "X-Partner-Code": "x" } }), env);
    await worker.fetch(call("/partners", { method: "POST", headers: { ...authed, "CF-Connecting-IP": ip }, body: "{}" }), env);
    assert.deepEqual(env.LIMITER_LOGIN.keys, key48 ? [`login:${key}`, `login48:${key48}`] : [`login:${key}`], ip);
    assert.deepEqual(env.LIMITER_LOGIN_ALL.keys, ["login:all"], ip);
    assert.deepEqual(env.LIMITER_READ.keys, [`partner:${key}`], ip);
    assert.deepEqual(env.LIMITER.keys, [`partners:${key}`], ip);
  }
  const a = lockedEnv({ LIMITER_LOGIN: failLimiter() });
  for (let i = 0; i < 10; i += 1) await loginFrom(a, "nope", `2001:db8:1:2::${i + 1}`);
  assert.equal((await loginFrom(a, PASSWORD, "2001:db8:1:2:ffff::1")).status, 429, "another address in the same /64 shares the count");
  assert.equal((await loginFrom(a, PASSWORD, "2001:db8:1:3::1")).status, 429, "the next /64 in the same /48 shares the /48 count");
  assert.equal((await loginFrom(a, PASSWORD, "2001:db8:2::1")).status, 200, "another /48 does not");
});

test("a partner password equal to any secret gets one generic answer, and changes are limited before any compare", async () => {
  const env = lockedEnv();
  const post = (code, ip = "198.51.100.4") => worker.fetch(call("/partners", {
    method: "POST", headers: { ...authed, "CF-Connecting-IP": ip }, body: JSON.stringify({ name: "B", code, build: "latest" }),
  }), env);
  const answers = new Set();
  for (const code of [PASSWORD, ` ${PASSWORD.toUpperCase()} `, TEAM_CODE, "ingest-1234"]) {
    const response = await post(code);
    assert.equal(response.status, 400, code);
    answers.add(await response.text());
  }
  assert.deepEqual([...answers], ['{"ok":false,"error":"choose a different password"}']);
  const text = await (await post("uploader-pass-78")).text();
  assert.ok(!text.includes("team code") && !text.includes("different"), "a near miss saves, with no hint");
  const limited = lockedEnv({ LIMITER: { limit: async () => ({ success: false }) } });
  limited.MAP.get = async () => { throw new Error("read before the limit"); };
  limited.MAP.put = async () => { throw new Error("write before the limit"); };
  for (const method of ["POST", "DELETE"]) {
    const response = await worker.fetch(call("/partners?name=B", { method, headers: authed, body: method === "POST" ? JSON.stringify({ name: "B", code: PASSWORD, build: "latest" }) : undefined }), limited);
    assert.equal(response.status, 429, method);
  }
  const reads = lockedEnv({ LIMITER: { limit: async () => ({ success: false }) }, LIMITER_READ: { limit: async () => ({ success: false }) } });
  assert.equal((await worker.fetch(call("/partners", { headers: authed }), reads)).status, 200, "reading the list needs only the token");
});

test("with LOCKDOWN=required a missing or weak password shuts everything, never reopening the old mode", async () => {
  const paths = [
    ["GET", "/asset?tag=build-432-53fdd69&name=release.json"], ["POST", "/results"], ["GET", "/map"], ["GET", "/partners"],
    ["GET", "/partner/map"], ["POST", "/plans"], ["GET", "/login"], ["POST", "/login"], ["GET", "/builds"], ["GET", "/"], ["GET", "/nothing"],
  ];
  for (const password of [undefined, "", "short-pass", "aaaabbbbccccdddd"]) {
    const env = { ...lockedEnv(), UPLOADER_PASSWORD: password, LOCKDOWN: "required" };
    let github = 0;
    await withFetch(async () => { github += 1; return new Response("{}"); }, async () => {
      for (const [method, path] of paths) {
        const response = await worker.fetch(call(path, {
          method, body: method === "POST" ? JSON.stringify({ title: "Robot data 2026-10-26", body: "Uploader x\n\nrow", code: TEAM_CODE }) : undefined,
          headers: { "X-Team-Code": TEAM_CODE, "X-Scourge-Client": "x", "X-Partner-Code": "archive-pass" },
        }), env);
        assert.equal(response.status, 500, `${password} ${method} ${path}`);
        assert.deepEqual(await response.json(), { ok: false, error: "not configured" });
      }
    });
    assert.equal(github, 0);
    const put = await worker.fetch(call("/map/recorded", { method: "PUT", headers: { Authorization: "Bearer ingest-1234" }, body: "{}" }), env);
    assert.equal(put.status, 200, "CI's ingest keeps working");
  }
  const ready = lockedEnv({ LOCKDOWN: "required" });
  assert.equal((await worker.fetch(call("/session", { headers: authed }), ready)).status, 200, "required plus a good setup is lockdown");
  const other = { ...lockedEnv(), UPLOADER_PASSWORD: undefined, LOCKDOWN: "yes" };
  assert.equal((await worker.fetch(call("/map", { headers: { "X-Team-Code": TEAM_CODE } }), other)).status, 200, "only the exact value turns it on");
});

test("login also counts the IPv6 /48 and every sign-in everywhere; any one running out is 429", async () => {
  const all = lockedEnv({ LIMITER_LOGIN_ALL: { limit: async ({ key }) => ({ success: key !== "login:all" }) } });
  assert.equal((await loginFrom(all, PASSWORD)).status, 429, "the global count");
  const net = lockedEnv({ LIMITER_LOGIN: { limit: async ({ key }) => ({ success: !key.startsWith("login48:") }) } });
  assert.equal((await loginFrom(net, PASSWORD, "2001:db8:9:1::5")).status, 429, "the /48 count");
  assert.equal((await loginFrom(net, PASSWORD, "198.51.100.8")).status, 200, "IPv4 has no /48 count");
  const counted = lockedEnv({ LIMITER_LOGIN_ALL: failLimiter(60) });
  for (let i = 0; i < 60; i += 1) await loginFrom(counted, "nope", `192.0.2.${i}`);
  assert.equal((await loginFrom(counted, PASSWORD, "203.0.113.200")).status, 429, "60 tries from 60 addresses use up the minute");
});

test("login refuses a code the installer could never send, like a wrong one", async () => {
  const long = "Abcdefgh-1".repeat(13); // 130 printable characters
  const env = { ...lockedEnv(), UPLOADER_PASSWORD: long };
  const response = await loginFrom(env, long);
  assert.equal(response.status, 401);
  assert.deepEqual(await response.json(), { ok: false, error: "wrong password" });
  const okEnv = { ...lockedEnv(), UPLOADER_PASSWORD: long.slice(0, 128) };
  assert.equal((await loginFrom(okEnv, long.slice(0, 128))).status, 200, "128 is allowed");
  assert.equal((await loginFrom(lockedEnv(), `${PASSWORD}\u00e9`)).status, 401);
  assert.equal((await loginFrom(lockedEnv(), `${PASSWORD}\n`)).status, 401);
});

test("the locked /asset cache is never served by the open path, which never sends the token", async () => {
  const store = new Map();
  globalThis.caches = { default: {
    match: async (req) => { const r = store.get(req.url); return r ? r.clone() : undefined; },
    put: async (req, res) => { store.set(req.url, res); },
  } };
  try {
    const { stub } = github({ assets: { "build-620-48db8c6": { "release.json": "locked-copy" } } });
    const locked = await withFetch(stub, () => worker.fetch(call("/asset?tag=build-620-48db8c6&name=release.json", { headers: authed }), lockedEnv()));
    assert.equal(await locked.text(), "locked-copy");
    assert.deepEqual([...store.keys()], ["https://locked-asset-cache.invalid/build-620-48db8c6/release.json"]);
    const calls = [];
    const open = await withFetch(async (url, options) => {
      calls.push({ url: String(url), auth: options?.headers?.Authorization ?? null });
      return new Response("public-copy", { status: 200 });
    }, () => worker.fetch(call("/asset?tag=build-620-48db8c6&name=release.json"), { GITHUB_TOKEN: "gh-token" }));
    assert.equal(await open.text(), "public-copy", "a miss for the open path, not the locked copy");
    assert.deepEqual(calls, [{ url: "https://github.com/Whyater/40217S-Uploader/releases/download/build-620-48db8c6/release.json", auth: null }]);
  } finally {
    delete globalThis.caches;
  }
});

test("a partner password can't be the team's own name, or the name with up to 4 characters added", async () => {
  const env = lockedEnv();
  const post = (name, code) => worker.fetch(call("/partners", { method: "POST", headers: authed, body: JSON.stringify({ name, code, build: "latest" }) }), env);
  for (const code of ["ironlions", "Iron-Lions!", "iron lions", "ironlions1234", "2026ironlions", "xironlionsx"]) {
    const response = await post("Iron Lions", code);
    assert.equal(response.status, 400, code);
    assert.deepEqual(await response.json(), { ok: false, error: "choose a different password" });
  }
  assert.equal((await post("Iron Lions", "ironlions12345")).status, 201, "5 extra characters is allowed");
  assert.equal((await post("!!!", "punctuation-team")).status, 201, "a name with no letters or digits checks nothing");
});

/* ---------- CSRF ---------- */

test("a cookie-authenticated change needs X-Scourge-Client; a token-header change does not", async () => {
  const env = lockedEnv();
  const { cookie } = await login(env);
  const body = JSON.stringify({ name: "Archive", code: "harbor-key-1", build: "latest" });
  const bare = await worker.fetch(call("/partners", { method: "POST", headers: { Cookie: cookie }, body }), env);
  assert.equal(bare.status, 403);
  assert.equal(env.MAP.store.get("partners"), undefined);
  const withClient = await worker.fetch(call("/partners", { method: "POST", headers: { Cookie: cookie, "X-Scourge-Client": "web" }, body }), env);
  assert.equal(withClient.status, 201);
  const del = await worker.fetch(call("/partners?name=Archive", { method: "DELETE", headers: { Cookie: cookie } }), env);
  assert.equal(del.status, 403);
  const byHeader = await worker.fetch(call("/partners?name=Archive", { method: "DELETE", headers: authed }), env);
  assert.equal(byHeader.status, 200);
  const read = await worker.fetch(call("/map", { headers: { Cookie: cookie } }), env);
  assert.equal(read.status, 200, "a read needs no client header");
});

/* ---------- every gate ---------- */

test("every gated route is 401 without auth and touches neither GitHub nor the store", async () => {
  const env = lockedEnv();
  env.MAP.get = async () => { throw new Error("read without auth"); };
  let github = 0;
  await withFetch(async () => { github += 1; return new Response("{}"); }, async () => {
    const routes = [
      ["GET", "/app.js"], ["GET", "/builds"], ["GET", "/asset?tag=build-432-53fdd69&name=release.json"],
      ["GET", "/asset?tag=latest&name=release.json"], ["GET", "/manifest?app=windows"], ["GET", "/download?app=windows"],
      ["GET", "/download?app=mac"], ["GET", "/map"], ["GET", "/partners"], ["GET", "/session"],
    ];
    for (const [method, path] of routes) {
      for (const headers of [{}, { "X-Team-Code": PASSWORD }, { "X-Scourge-Session": "v1.1.x" }, { Cookie: "scourge_session=v1.1.x" }]) {
        const response = await worker.fetch(call(path, { method, headers }), env);
        assert.equal(response.status, 401, `${path} ${JSON.stringify(headers)}`);
      }
    }
    const results = await worker.fetch(call("/results", {
      method: "POST", headers: { "X-Scourge-Client": "x", "Content-Type": "application/json" },
      body: JSON.stringify({ title: "Robot data 2026-10-26", body: "Uploader x\n\nrow" }),
    }), env);
    assert.equal(results.status, 401);
    const plans = await worker.fetch(call("/plans", { method: "POST", headers: { "X-Scourge-Client": "x" }, body: "{}" }), env);
    assert.equal(plans.status, 401);
  });
  assert.equal(github, 0);
  assert.deepEqual(env.ASSETS.calls, []);
});

test("an unauthenticated page view gets the sign-in page, which says nothing about the team's work", async () => {
  const env = lockedEnv();
  for (const [path, headers] of [["/", { Accept: "text/html,application/xhtml+xml" }], ["/index.html", {}], ["/login", {}], ["/protocol/", {}]]) {
    const response = await worker.fetch(call(path, { headers }), env);
    assert.equal(response.status, 200, path);
    assert.equal(response.headers.get("Cache-Control"), "no-store");
    assert.match(response.headers.get("Content-Type"), /text\/html/);
    assert.match(response.headers.get("Content-Security-Policy"), /frame-ancestors 'none'/);
    const html = await response.text();
    assert.match(html, /40217S Scourge/);
    assert.equal((html.match(/type="password"/g) ?? []).length, 1);
    for (const word of ["Skills", "AWP", "build-", "app.js", "releases", "route", "Route", "github"]) {
      assert.ok(!html.includes(word), word);
    }
    const nonce = /script-src 'nonce-([^']+)'/.exec(response.headers.get("Content-Security-Policy"))[1];
    assert.ok(html.includes(`<script nonce="${nonce}">`));
  }
  assert.deepEqual(env.ASSETS.calls, []);
});

test("the sign-in page only sends people to paths on this site", async () => {
  const html = await (await worker.fetch(call("/login"), lockedEnv())).text();
  assert.match(html, /next\.charAt\(0\) !== '\/' \|\| next\.charAt\(1\) === '\/' \|\| next\.charAt\(1\) === '\\\\'/);
  assert.match(html, /u\.origin !== location\.origin/);
});

test("the partner files are served without signing in, and /partner goes to the page", async () => {
  const env = lockedEnv();
  for (const path of ["/partner.html", "/partner.js", "/partnerdata.js", "/mapdata.js", "/map.html", "/styles.css", "/manifest.webmanifest", "/icons/icon-192.png"]) {
    const response = await worker.fetch(call(path), env);
    assert.equal(response.status, 200, path);
    assert.equal(await response.text(), WEB_FILES[path][0]);
  }
  const redirect = await worker.fetch(call("/partner?x=1"), env);
  assert.equal(redirect.status, 302);
  assert.equal(redirect.headers.get("Location"), `${ORIGIN}/partner.html?x=1`);
  assert.equal((await worker.fetch(call("/partner.js", { method: "POST", body: "x" }), env)).status, 405);
  // Not on the list, so gated.
  assert.equal((await worker.fetch(call("/icons/"), env)).status, 200, "a folder path is a page view: sign-in page");
  assert.equal((await worker.fetch(call("/app.js"), env)).status, 401);
  assert.equal((await worker.fetch(call("/mapcloud.js"), env)).status, 401, "only the listed map file is public");
});

test("web/ is asked for the decoded path that was checked, not the raw one", async () => {
  const env = lockedEnv();
  assert.equal((await worker.fetch(call("/partner%2Ejs"), env)).status, 200);
  assert.equal((await worker.fetch(call("/ap%70.js", { headers: authed }), env)).status, 200);
  assert.equal((await worker.fetch(call("/ap%70.js"), env)).status, 401, "decoded, it is a gated file");
  assert.deepEqual(env.ASSETS.calls, ["/partner.js", "/app.js"]);
});

test("signed in, files come from web/ with private caching, pages with no-store", async () => {
  const env = lockedEnv();
  const { cookie } = await login(env);
  const page = await worker.fetch(call("/", { headers: { Cookie: cookie, Accept: "text/html" } }), env);
  assert.equal(page.status, 200);
  assert.equal(await page.text(), WEB_FILES["/index.html"][0]);
  assert.equal(page.headers.get("Cache-Control"), "no-store");
  const script = await worker.fetch(call("/app.js", { headers: { Cookie: cookie } }), env);
  assert.equal(script.status, 200);
  assert.equal(script.headers.get("Cache-Control"), "private, no-cache");
  const byHeader = await worker.fetch(call("/app.js", { headers: authed }), env);
  assert.equal(byHeader.status, 200);
  assert.deepEqual(env.ASSETS.calls, ["/index.html", "/app.js", "/app.js"]);
});

test("signed in, anything but GET or HEAD on a web file is refused without touching web/", async () => {
  const env = lockedEnv();
  const { cookie } = await login(env);
  for (const method of ["POST", "PUT", "DELETE", "PATCH"]) {
    const headers = { Cookie: cookie, "X-Scourge-Client": "web" };
    const response = await worker.fetch(call("/app.js", { method, headers, body: "x" }), env);
    assert.equal(response.status, 405, method);
    const byHeader = await worker.fetch(call("/index.html", { method, headers: authed, body: "x" }), env);
    assert.equal(byHeader.status, 405, method);
  }
  const head = await worker.fetch(call("/app.js", { method: "HEAD", headers: { Cookie: cookie } }), env);
  assert.equal(head.status, 200);
  assert.deepEqual(env.ASSETS.calls, ["/app.js"]);
});

test("a /map/sim/ path that can't be decoded is a 400, not a crash", async () => {
  for (const env of [lockedEnv(), { ...lockedEnv(), UPLOADER_PASSWORD: undefined }]) {
    const response = await worker.fetch(call("/map/sim/%E0%A4%A", { method: "PUT", headers: { Authorization: "Bearer ingest-1234" }, body: "{}" }), env);
    assert.equal(response.status, 400);
  }
});

test("the web tests and web/package.json are never served, even signed in", async () => {
  const env = lockedEnv();
  const { cookie } = await login(env);
  const paths = [
    "/test/builds.test.mjs", "/test", "/test/", "/TEST/builds.test.mjs", "/%74est/builds.test.mjs", "/test%2Fbuilds.test.mjs",
    "/icons/..%2Ftest%2Fbuilds.test.mjs", "/icons/%2e%2e/test/builds.test.mjs", "/package.json", "/Package.json",
    "/%70ackage.json", "/.assetsignore", "/icons/.hidden", "//test/builds.test.mjs", "/x%5C..%5Ctest", "/%E0%A4%A",
    "/icons/%252e%252e/app.js", "/%2570artner.js", "/app%2525.js",
  ];
  for (const path of paths) {
    const response = await worker.fetch(new Request(ORIGIN + path, { headers: { Cookie: cookie, Accept: "text/html" } }), env);
    assert.equal(response.status, 404, path);
  }
  assert.deepEqual(env.ASSETS.calls, []);
});

/* ---------- GitHub-backed routes ---------- */

function release(tag, extra = {}) {
  return { tag_name: tag, name: `Name ${tag}`, published_at: "2026-12-01T00:00:00Z", draft: false, body: "secret notes", assets: [], ...extra };
}

function github({ releases = [], latest = null, files = {}, assets = {} } = {}) {
  const calls = [];
  const stub = async (url, options = {}) => {
    const href = String(url);
    calls.push({ url: href, auth: options.headers?.Authorization ?? null, accept: options.headers?.Accept ?? null, redirect: options.redirect });
    const page = /\/releases\?per_page=100&page=(\d+)$/.exec(href);
    if (page) return Response.json(releases.slice((Number(page[1]) - 1) * 100, Number(page[1]) * 100));
    if (href === `${REPO_API}/releases/latest`) return latest ? Response.json(release(latest)) : new Response("{}", { status: 404 });
    const content = /\/contents\/([^?]+)\?ref=main$/.exec(href);
    if (content) return content[1] in files ? new Response(files[content[1]]) : new Response("{}", { status: 404 });
    const byTag = /\/releases\/tags\/([^/]+)$/.exec(href);
    if (byTag) {
      const tag = decodeURIComponent(byTag[1]);
      if (!assets[tag]) return new Response("{}", { status: 404 });
      return Response.json({ tag_name: tag, assets: Object.keys(assets[tag]).map((name, i) => ({ id: 100 + i, name, size: assets[tag][name].length })) });
    }
    const asset = /\/releases\/assets\/(\d+)$/.exec(href);
    if (asset) return new Response(null, { status: 302, headers: { Location: `https://objects.example/signed/${asset[1]}?sig=1` } });
    const signed = /^https:\/\/objects\.example\/signed\/(\d+)/.exec(href);
    if (signed) {
      const all = Object.values(assets).flatMap((files) => Object.values(files));
      return new Response(all[Number(signed[1]) - 100]);
    }
    return new Response("unexpected", { status: 500 });
  };
  return { calls, stub };
}


test("/builds lists robot build releases only, newest first, without notes, plus latest and full builds", async () => {
  const releases = [
    release("build-620-48db8c6", { published_at: "2026-12-06T00:00:00Z" }),
    release("mac-uploader-1.11.1", { published_at: "2026-12-07T00:00:00Z" }),
    release("build-621-aaaaaaa", { draft: true, published_at: null }),
    release("build-617-1234567", { published_at: "2026-12-05T00:00:00Z" }),
    release("chronos-601", { published_at: "2026-12-05T00:00:00Z" }),
    release("build-619-ABCDEF0"),
  ];
  const { calls, stub } = github({ releases, latest: "build-620-48db8c6", files: { "full-builds.json": '{"version":1,"builds":[{"tag":"build-620-48db8c6","note":"n"}]}' } });
  const env = lockedEnv();
  const body = await withFetch(stub, async () => (await worker.fetch(call("/builds", { headers: authed }), env)).json());
  assert.deepEqual(Object.keys(body).sort(), ["full_builds", "latest", "ok", "releases"]);
  assert.equal(body.latest, "build-620-48db8c6");
  assert.deepEqual(body.releases, [
    { tag: "build-620-48db8c6", name: "Name build-620-48db8c6", published_at: "2026-12-06T00:00:00Z" },
    { tag: "build-617-1234567", name: "Name build-617-1234567", published_at: "2026-12-05T00:00:00Z" },
  ]);
  assert.equal(body.full_builds.builds[0].tag, "build-620-48db8c6");
  assert.ok(!JSON.stringify(body.releases).includes("secret notes"));
  for (const c of calls) {
    assert.ok(c.url.startsWith("https://api.github.com/"), c.url);
    assert.equal(c.auth, "Bearer gh-token");
  }
  assert.ok(calls.some((c) => c.url.includes("/contents/full-builds.json?ref=main") && c.accept === "application/vnd.github.raw"));
  // Answers are kept for a minute: a second ask goes nowhere.
  const before = calls.length;
  await withFetch(stub, () => worker.fetch(call("/builds", { headers: authed }), env));
  assert.equal(calls.length, before);
});

test("/builds pages through 100 at a time and stops at 1000; missing latest and full builds are null", async () => {
  const releases = Array.from({ length: 1150 }, (_, i) => release(`build-${2000 - i}-${String(i).padStart(7, "0")}`, {
    published_at: new Date(Date.UTC(2026, 0, 1) + (2000 - i) * 60_000).toISOString(),
  }));
  const { calls, stub } = github({ releases });
  const body = await withFetch(stub, async () => (await worker.fetch(call("/builds", { headers: authed }), lockedEnv())).json());
  assert.equal(body.releases.length, 1000);
  assert.equal(body.releases[0].tag, "build-2000-0000000");
  assert.equal(calls.filter((c) => c.url.includes("per_page=100")).length, 10);
  assert.equal(body.latest, null);
  assert.equal(body.full_builds, null);
});

test("/builds is 502 when GitHub fails, and that failure is not kept", async () => {
  let fail = true;
  const good = github({ releases: [release("build-1-aaaaaaa")] });
  const env = lockedEnv();
  const stub = async (url, options) => (fail ? new Response("down", { status: 500 }) : good.stub(url, options));
  const original = globalThis.setTimeout;
  globalThis.setTimeout = (fn) => original(fn, 0);
  try {
    assert.equal((await withFetch(stub, () => worker.fetch(call("/builds", { headers: authed }), env))).status, 502);
    fail = false;
    assert.equal((await withFetch(stub, () => worker.fetch(call("/builds", { headers: authed }), env))).status, 200);
  } finally {
    globalThis.setTimeout = original;
  }
});

test("/manifest gives version, hash and the relay download path", async () => {
  const sha = "a".repeat(64);
  const { stub } = github({ files: { "uploader.json": JSON.stringify({ version: "2.11.1", sha256: sha, results_url: "x" }), "mac-uploader.json": JSON.stringify({ version: "1.11.1", sha256: sha, url: "https://github.com/x" }) } });
  await withFetch(stub, async () => {
    const env = lockedEnv();
    const win = await worker.fetch(call("/manifest?app=windows", { headers: authed }), env);
    assert.deepEqual(await win.json(), { ok: true, version: "2.11.1", sha256: sha, download: "/download?app=windows" });
    const mac = await worker.fetch(call("/manifest?app=mac", { headers: authed }), env);
    assert.deepEqual(await mac.json(), { ok: true, version: "1.11.1", sha256: sha, download: "/download?app=mac" });
    assert.equal((await worker.fetch(call("/manifest?app=linux", { headers: authed }), env)).status, 400);
    assert.equal((await worker.fetch(call("/manifest?app=__proto__", { headers: authed }), env)).status, 400);
  });
});

test("/download serves the exact script bytes and the Mac zip, never sending the token to the download host", async () => {
  const script = "﻿# script\r\nWrite-Host 'hi'\r\n";
  const scriptBytes = new TextEncoder().encode(script);
  const sha = Buffer.from(await crypto.subtle.digest("SHA-256", scriptBytes)).toString("hex");
  const zip = "PK\u0003\u0004zip-bytes";
  const { calls, stub } = github({
    files: {
      "uploader.json": JSON.stringify({ version: "2.11.1", sha256: sha }),
      "mac-uploader.json": JSON.stringify({ version: "1.11.1", sha256: "b".repeat(64) }),
      "ScourgeUploader.ps1": scriptBytes,
    },
    assets: { "mac-uploader-1.11.1": { "ScourgeUploader-mac.zip": zip } },
  });
  await withFetch(stub, async () => {
    const env = lockedEnv();
    const win = await worker.fetch(call("/download?app=windows", { headers: authed }), env);
    assert.equal(win.status, 200);
    assert.deepEqual(new Uint8Array(await win.arrayBuffer()), scriptBytes);
    assert.equal(win.headers.get("Cache-Control"), "private, no-store");
    const mac = await worker.fetch(call("/download?app=mac", { headers: authed }), env);
    assert.equal(mac.status, 200);
    assert.equal(await mac.text(), zip);
    assert.equal(mac.headers.get("Content-Type"), "application/zip");
  });
  assert.ok(calls.some((c) => c.url === `${REPO_API}/releases/tags/mac-uploader-1.11.1`));
  const pointer = calls.find((c) => /\/releases\/assets\/\d+$/.test(c.url));
  assert.equal(pointer.auth, "Bearer gh-token");
  assert.equal(pointer.accept, "application/octet-stream");
  assert.equal(pointer.redirect, "manual");
  const signed = calls.find((c) => c.url.startsWith("https://objects.example/"));
  assert.equal(signed.auth, null, "the signed download host never sees the token");
});

test("/download refuses a file over its limit", async () => {
  const { stub } = github({
    files: { "uploader.json": JSON.stringify({ version: "2.11.1", sha256: "c".repeat(64) }), "ScourgeUploader.ps1": "x".repeat(2_000_001) },
  });
  const response = await withFetch(stub, () => worker.fetch(call("/download?app=windows", { headers: authed }), lockedEnv()));
  assert.equal(response.status, 502);
});

test("/asset with tag=latest resolves the Latest release, through the API, token kept off the download host", async () => {
  const { calls, stub } = github({ latest: "build-620-48db8c6", assets: { "build-620-48db8c6": { "release.json": '{"a":1}' } } });
  const env = lockedEnv();
  const { cookie } = await login(env);
  const response = await withFetch(stub, () => worker.fetch(call("/asset?tag=latest&name=release.json", { headers: { Cookie: cookie } }), env));
  assert.equal(response.status, 200);
  assert.equal(await response.text(), '{"a":1}');
  assert.equal(response.headers.get("X-Build-Tag"), "build-620-48db8c6");
  assert.equal(response.headers.get("Cache-Control"), "private, no-cache");
  assert.ok(!calls.some((c) => c.url.startsWith("https://github.com/")), "no public download address");
  assert.equal(calls.find((c) => c.url.startsWith("https://objects.example/")).auth, null);
  const named = await withFetch(stub, () => worker.fetch(call("/asset?tag=build-620-48db8c6&name=release.json", { headers: authed }), env));
  assert.equal(named.headers.get("Cache-Control"), "private, max-age=86400");
  const bad = await withFetch(stub, () => worker.fetch(call("/asset?tag=build-620-48db8c6&name=secrets.txt", { headers: authed }), env));
  assert.equal(bad.status, 400);
  const missing = await withFetch(stub, () => worker.fetch(call("/asset?tag=build-999-0000000&name=release.json", { headers: authed }), env));
  assert.equal(missing.status, 404);
});

test("/asset with tag=latest and no Latest robot build is 404", async () => {
  const { stub } = github({ latest: "mac-uploader-1.11.1" });
  const response = await withFetch(stub, () => worker.fetch(call("/asset?tag=latest&name=release.json", { headers: authed }), lockedEnv()));
  assert.equal(response.status, 404);
});

test("the edge cache is only read after the auth check", async () => {
  const reads = [];
  globalThis.caches = { default: { match: async (req) => { reads.push(req.url); return undefined; }, put: async () => {} } };
  try {
    const env = lockedEnv();
    for (const path of ["/builds", "/asset?tag=build-620-48db8c6&name=release.json", "/download?app=windows", "/manifest?app=mac"]) {
      await worker.fetch(call(path), env);
    }
    assert.deepEqual(reads, []);
  } finally {
    delete globalThis.caches;
  }
});

test("/install.ps1 is public plain text from main", async () => {
  const { calls, stub } = github({ files: { "install.ps1": "# installer\n" } });
  const response = await withFetch(stub, () => worker.fetch(call("/install.ps1"), lockedEnv()));
  assert.equal(response.status, 200);
  assert.equal(await response.text(), "# installer\n");
  assert.match(response.headers.get("Content-Type"), /^text\/plain/);
  assert.equal(calls[0].url, `${REPO_API}/contents/install.ps1?ref=main`);
  assert.equal(calls[0].auth, "Bearer gh-token");
});

/* ---------- results and CORS ---------- */

test("in lockdown /results needs a session and labels every send", async () => {
  const sent = [];
  const stub = async (_u, options) => { const f = JSON.parse(options.body); sent.push(f); return Response.json({ number: 1, labels: (f.labels ?? []).map((name) => ({ name })) }, { status: 201 }); };
  const env = lockedEnv();
  const { cookie } = await login(env);
  const send = (headers) => withFetch(stub, () => worker.fetch(call("/results", {
    method: "POST", headers: { "Content-Type": "application/json", ...headers },
    body: JSON.stringify({ title: "Robot data 2026-10-26", body: "Uploader x\n\nrow" }),
  }), env));
  assert.equal((await send({ "X-Scourge-Client": "x", "X-Team-Code": TEAM_CODE })).status, 401);
  assert.equal((await send({ "X-Scourge-Client": "x", "X-Team-Code": PASSWORD })).status, 401);
  const ok = await send({ "X-Scourge-Client": "x", ...authed });
  assert.deepEqual(await ok.json(), { ok: true, issues: [1], on_map: true });
  const byCookie = await send({ "X-Scourge-Client": "web", Cookie: cookie });
  assert.equal(byCookie.status, 201);
  assert.equal((await send({ Cookie: cookie })).status, 403);
  assert.deepEqual(sent.map((s) => s.labels), [["team"], ["team"]]);
});

test("CORS names the Worker's own origin when the page calls from it, and the Pages origin otherwise", async () => {
  const env = lockedEnv();
  const own = await worker.fetch(call("/map", { headers: { ...authed, Origin: ORIGIN } }), env);
  assert.equal(own.headers.get("Access-Control-Allow-Origin"), ORIGIN);
  const pages = await worker.fetch(call("/map", { headers: { ...authed, Origin: "https://whyater.github.io" } }), env);
  assert.equal(pages.headers.get("Access-Control-Allow-Origin"), "https://whyater.github.io");
  const evil = await worker.fetch(call("/map", { headers: { ...authed, Origin: "https://evil.example" } }), env);
  assert.equal(evil.headers.get("Access-Control-Allow-Origin"), "https://whyater.github.io");
  assert.equal(own.headers.get("Access-Control-Allow-Credentials"), null);
});

/* ---------- partners ---------- */

const archive = { name: "Archive", code: "archive-pass", build: "latest", added: "2026-11-09T00:00:00.000Z" };

function partnerEnv(teams) {
  const env = lockedEnv();
  env.MAP.store.set("partners", JSON.stringify({ version: 1, teams }));
  return env;
}
const partnerMap = (env, code = "archive-pass") => worker.fetch(call("/partner/map", { headers: { "X-Partner-Code": code } }), env);

test("an old team with no route list sees only the match autonomous", async () => {
  const text = await (await partnerMap(partnerEnv([archive]))).text();
  const body = JSON.parse(text);
  assert.deepEqual(body.routes.map((r) => r.id), ["awp-L", "awp-R"]);
  for (const leak of ["skills", "Skills", "recf", "assumptions", "calibrated", "commit", "run-1", "sessions", "label", "plans", "slot", "field"]) {
    assert.ok(!text.includes(leak), leak);
  }
});

test("a team allowed Skills gets it rebuilt; a team not allowed never sees it", async () => {
  const env = partnerEnv([{ ...archive, routes: ["awp-L", "skills"] }, { name: "Other", code: "other-pass", build: "latest", added: archive.added, routes: ["awp-R"] }]);
  const text = await (await partnerMap(env)).text();
  const body = JSON.parse(text);
  assert.deepEqual(body.routes.map((r) => r.id), ["awp-L", "skills"]);
  const skills = body.routes[1];
  assert.deepEqual(Object.keys(skills).sort(), ["events", "id", "name", "samples", "side", "total_ms"]);
  assert.equal(skills.side, "L");
  assert.equal(skills.name, `Skills ${"x".repeat(53)}`, "trimmed, then cut to 60 characters");
  for (const leak of ["assumptions", "calibrated", "commit", "run-1", "label", "plans", "slot", "field", "pinnacle", "recf"]) {
    assert.ok(!text.includes(leak), leak);
  }
  const other = await (await partnerMap(env, "other-pass")).json();
  assert.deepEqual(other.routes.map((r) => r.id), ["awp-R"]);
  const none = partnerEnv([{ ...archive, routes: [] }]);
  assert.deepEqual((await (await partnerMap(none)).json()).routes, []);
  const damaged = partnerEnv([{ ...archive, routes: "skills" }]);
  assert.deepEqual((await (await partnerMap(damaged)).json()).routes, [], "a list that isn't a list fails closed");
});

test("a Pinnacle route is never sent, even when allowed; Skills and Override routes are", async () => {
  const env = partnerEnv([{ ...archive, routes: ["awp-L", "skills", "recf"] }]);
  const sim = JSON.parse(env.MAP.store.get("sim/latest"));
  sim.routes.push({ ...sim.routes[0], id: "odd-field", field: "moon" }, { ...sim.routes[0], id: "plain-override", field: "override" });
  env.MAP.store.set("sim/latest", JSON.stringify(sim));
  env.MAP.store.set("partners", JSON.stringify({ version: 1, teams: [{ ...archive, routes: ["awp-L", "skills", "recf", "odd-field", "plain-override"] }] }));
  const body = await (await partnerMap(env)).json();
  assert.deepEqual(body.routes.map((r) => r.id), ["awp-L", "skills", "plain-override"]);
});

test("/partner/map counts every attempt before the compare, under its own key", async () => {
  const env = partnerEnv([archive]);
  env.LIMITER_READ = failLimiter(30);
  env.LIMITER_LOGIN = failLimiter();
  const from = (code) => worker.fetch(call("/partner/map", { headers: { "X-Partner-Code": code, "CF-Connecting-IP": "192.0.2.7" } }), env);
  for (let i = 0; i < 15; i += 1) assert.equal((await from("archive-pass")).status, 200);
  for (let i = 0; i < 15; i += 1) assert.equal((await from(`nope-${i}`)).status, 401);
  assert.equal(env.LIMITER_READ.counts.get("partner:192.0.2.7"), 30);
  assert.equal((await from("archive-pass")).status, 429, "the 31st is refused even with the right code");
  assert.equal((await loginFrom(env, PASSWORD, "192.0.2.7")).status, 200, "the team login is a separate count");
  const env2 = partnerEnv([archive]);
  env2.LIMITER_READ = { limit: async () => ({ success: false }) };
  env2.MAP.get = async () => { throw new Error("read before the limit"); };
  assert.equal((await worker.fetch(call("/partner/map", { headers: { "X-Partner-Code": "archive-pass" } }), env2)).status, 429);
});

test("in lockdown a partner password needs 8 characters, and a stored short one opens nothing until replaced", async () => {
  const short = { name: "Short", code: "seven77", build: "latest", added: archive.added }; // saved before the minimum
  const env = partnerEnv([archive, short]);
  const post = (body) => worker.fetch(call("/partners", { method: "POST", headers: authed, body: JSON.stringify(body) }), env);
  assert.equal((await partnerMap(env, "seven77")).status, 401, "a stored short password no longer opens the map");
  const list = await (await worker.fetch(call("/partners", { headers: authed }), env)).json();
  assert.equal(list.teams.find((t) => t.name === "Short").needs_new_password, true);
  assert.equal("needs_new_password" in list.teams.find((t) => t.name === "Archive"), false);
  const tooShort = await post({ name: "New", code: "seven66", build: "latest" });
  assert.equal(tooShort.status, 400);
  assert.match((await tooShort.json()).error, /8 to 64 characters/);
  assert.equal((await post({ name: "Short", code: "Seven77", build: "latest" })).status, 400, "re-saving the same short one is refused");
  assert.equal((await post({ name: "Short", code: "eight888", build: "latest" })).status, 200);
  assert.equal((await partnerMap(env, "eight888")).status, 200);
  assert.equal((await partnerMap(env)).status, 200, "a long stored password keeps working");
});

test("the owner sets routes per team; an update without routes keeps them; choices come from the latest build", async () => {
  const env = lockedEnv();
  const post = (body) => worker.fetch(call("/partners", { method: "POST", headers: authed, body: JSON.stringify(body) }), env);
  const added = await post({ name: "Archive", code: "harbor-key-1", build: "latest", routes: ["skills", "skills", "future-id"] });
  assert.equal(added.status, 201);
  assert.deepEqual((await added.json()).teams[0].routes, ["skills", "future-id"]);
  const updated = await post({ name: "archive", code: "harbor-key-2", build: "latest" });
  assert.deepEqual((await updated.json()).teams[0].routes, ["skills", "future-id"]);
  const list = await (await worker.fetch(call("/partners", { headers: authed }), env)).json();
  assert.deepEqual(list.route_choices, [
    { id: "awp-L", name: "AWP" }, { id: "awp-R", name: "AWP" }, { id: "skills", name: `Skills ${"x".repeat(53)}` }, { id: "recf", name: "RECF" },
  ]);
  for (const routes of ["skills", [1], ["bad id"], ["x".repeat(41)], Array.from({ length: 31 }, (_, i) => `r${i}`), null]) {
    const response = await post({ name: "Archive", code: "harbor-key-3", build: "latest", routes });
    assert.equal(response.status, 400, JSON.stringify(routes).slice(0, 40));
  }
  env.MAP.store.delete("sim/latest");
  assert.deepEqual((await (await worker.fetch(call("/partners", { headers: authed }), env)).json()).route_choices, []);
});

test("a partner password can't be the uploader password, the team code or the ingest token", async () => {
  const env = lockedEnv();
  for (const code of [PASSWORD, ` ${PASSWORD.toUpperCase()} `, TEAM_CODE, "ingest-1234"]) {
    const response = await worker.fetch(call("/partners", { method: "POST", headers: authed, body: JSON.stringify({ name: "B", code, build: "latest" }) }), env);
    assert.equal(response.status, 400, code);
  }
});

test("the uploader password never opens /partner/map, and a partner code opens nothing else", async () => {
  const env = partnerEnv([archive]);
  assert.equal((await partnerMap(env, PASSWORD)).status, 401);
  const { cookie } = await login(env);
  assert.equal((await worker.fetch(call("/partner/map", { headers: { Cookie: cookie } }), env)).status, 401);
  for (const path of ["/session", "/map", "/builds", "/app.js", "/practice.js", "/practice.css", "/practice", "/partners"]) {
    assert.equal((await worker.fetch(call(path, { headers: { "X-Team-Code": "archive-pass" } }), env)).status, 401, path);
    assert.equal((await worker.fetch(call(path, { headers: { "X-Partner-Code": "archive-pass" } }), env)).status, 401, path);
  }
  const login2 = await login(env, "archive-pass");
  assert.equal(login2.response.status, 401);
});

/* ---------- builds for more than one robot ---------- */

const CHRONOS = release("build-874-762d86a", { name: "RED Chronos (Build 874)", body: "Built from 762d86a: RED Chronos\n\nSlot 2: BLUE Chronos", published_at: "2026-12-12T21:26:38Z" });
const SUPERNOVA = release("supernova-build-12-abc1234", { name: "Supernova (Build 12)", body: "Built from abc1234: Supernova\n\nRobot: Supernova", published_at: "2027-01-05T00:00:00Z" });
// A robot the team no longer has: its builds stay in the private repository and reach nobody.
const FIREBALL = release("fireball-build-12-abc1234", { name: "Fireball (Build 12)", body: "Built from abc1234: Fireball\n\nRobot: Fireball", published_at: "2026-12-27T00:00:00Z" });
const METEOR = release("build-925-ad50dc5", { name: "Build 925 (ad50dc5)", body: "Built from ad50dc5: Build 925", published_at: "2026-12-16T20:51:43Z" });
const ODD = release("build-930-abc1234", { name: "Build 930 (abc1234)", body: "Robot: Nova", published_at: "2026-12-20T00:00:00Z" });

// github() above answers the Latest release with fixed notes; this one answers with the release itself.
// github() numbers files per release, so only one release (`filed`) has any.
function githubWith(releases, latest, filed = METEOR) {
  const base = github({ releases, assets: { [filed.tag_name]: { "release.json": `json of ${filed.tag_name}` } } });
  return async (url, options) => (String(url) === `${REPO_API}/releases/latest` ? Response.json(latest) : base.stub(url, options));
}

test("/builds says which robot each build is for, and leaves it out when the notes don't", async () => {
  const stub = githubWith([SUPERNOVA, FIREBALL, ODD, METEOR, CHRONOS, release("nova-build-3-abc1234")], METEOR);
  const body = await withFetch(stub, async () => (await worker.fetch(call("/builds", { headers: authed }), lockedEnv())).json());
  assert.deepEqual(body.releases.map((r) => [r.tag, r.robot]), [
    ["supernova-build-12-abc1234", "Supernova"], ["build-930-abc1234", undefined], ["build-925-ad50dc5", "Meteor"], ["build-874-762d86a", "Chronos"]]);
  assert.equal(body.latest, "build-925-ad50dc5");
});

test("another robot's build marked Latest by mistake never reaches the uploaders that take Latest", async () => {
  for (const wrong of [SUPERNOVA, CHRONOS]) {
    const stub = githubWith([SUPERNOVA, ODD, METEOR, CHRONOS], wrong);
    const env = lockedEnv();
    const body = await withFetch(stub, async () => (await worker.fetch(call("/builds", { headers: authed }), env)).json());
    assert.equal(body.latest, "build-925-ad50dc5", wrong.tag_name);
    const asset = await withFetch(stub, () => worker.fetch(call("/asset?tag=latest&name=release.json", { headers: authed }), env));
    assert.deepEqual([asset.headers.get("X-Build-Tag"), await asset.text()], ["build-925-ad50dc5", "json of build-925-ad50dc5"]);
  }
});

test("/asset serves a Supernova build by its tag and refuses robots it does not know", async () => {
  const stub = githubWith([SUPERNOVA], METEOR, SUPERNOVA);
  const ask = (tag) => withFetch(stub, () => worker.fetch(call(`/asset?tag=${tag}&name=release.json`, { headers: authed }), lockedEnv()));
  const ok = await ask("supernova-build-12-abc1234");
  assert.deepEqual([ok.status, await ok.text()], [200, "json of supernova-build-12-abc1234"]);
  for (const tag of ["nova-build-12-abc1234", FIREBALL.tag_name]) assert.equal((await ask(tag)).status, 400, tag);
});

/* ---------- Supernova's private repository ---------- */

const PRIVATE = "Whyater/40217S-Builds";
const privateEnv = (extra = {}) => lockedEnv({ BUILDS_REPOSITORY: PRIVATE, ...extra });

// Two repositories. asked keeps every api.github.com path, so a test can say where a build was looked for.
function twoRepos({ open = [], closed = [], closedStatus = 200, closedFull = null, full = { version: 1, builds: [] } } = {}) {
  const asked = [];
  const base = github({ releases: open, assets: { [METEOR.tag_name]: { "release.json": "meteor json" } } });
  const stub = async (url, options) => {
    const at = String(url).replace("https://api.github.com/repos/", "");
    asked.push(at);
    if (at.startsWith(`${PRIVATE}/`)) {
      if (closedStatus !== 200) return new Response("{}", { status: closedStatus });
      const path = at.slice(PRIVATE.length);
      if (path.startsWith("/releases?")) return Response.json(closed);
      if (path.startsWith("/releases/tags/")) {
        const found = closed.find((r) => path.endsWith(`/${r.tag_name}`));
        return found ? Response.json({ assets: [{ id: 7, name: "auton-test-hot.package.bin", size: 9 }] }) : new Response("{}", { status: 404 });
      }
      if (path === "/releases/assets/7") return new Response("slot two");
      if (path.startsWith("/contents/full-builds.json")) return closedFull ? Response.json(closedFull) : new Response("{}", { status: 404 });
      return new Response("{}", { status: 404 });
    }
    if (at.includes("/contents/full-builds.json")) return Response.json(full);
    if (at.endsWith("/releases/latest")) return Response.json(METEOR);
    return base.stub(url, options);
  };
  return { stub, asked };
}
const builds = (stub, env = privateEnv()) => withFetch(stub, async () => (await worker.fetch(call("/builds", { headers: authed }), env)).json());

test("private: /builds joins Supernova's own repository, and Latest stays Meteor's", async () => {
  const stray = release("build-999-abc1234", { name: "Build 999 (abc1234)", body: "Built from abc1234: Build 999", published_at: "2027-02-01T00:00:00Z" });
  const { stub } = twoRepos({
    open: [METEOR, CHRONOS], closed: [stray, FIREBALL, SUPERNOVA],
    full: { version: 1, builds: [{ tag: METEOR.tag_name, note: "m" }] },
    closedFull: { builds: [{ tag: SUPERNOVA.tag_name, note: "s" }, { tag: FIREBALL.tag_name, note: "old" }, { tag: "build-999-abc1234", note: "not its to say" }] },
  });
  const body = await builds(stub);
  assert.deepEqual(body.releases.map((r) => [r.tag, r.robot]), [[SUPERNOVA.tag_name, "Supernova"], [METEOR.tag_name, "Meteor"], [CHRONOS.tag_name, "Chronos"]]);
  assert.equal(body.latest, METEOR.tag_name);
  assert.deepEqual(body.full_builds.builds.map((b) => b.tag), [METEOR.tag_name, SUPERNOVA.tag_name]);
});

test("private: a Supernova build in the public repository is not listed", async () => {
  const body = await builds(twoRepos({ open: [SUPERNOVA, METEOR] }).stub);
  assert.deepEqual(body.releases.map((r) => r.tag), [METEOR.tag_name]);
  assert.equal("unreachable" in body, false, "an empty repository that answers is not unreachable");
});

test("private: no such repository, no access or an outage changes nothing for Meteor and Chronos", async () => {
  const plain = await builds(twoRepos({ open: [METEOR, CHRONOS] }).stub, lockedEnv());
  for (const closedStatus of [401, 403, 404]) {
    assert.deepEqual(await builds(twoRepos({ open: [METEOR, CHRONOS], closedStatus }).stub), { ...plain, unreachable: ["Supernova"] }, String(closedStatus));
  }
});

test("private: a repository that never answers holds nobody up, and is not asked again for a minute", async () => {
  const { stub, asked } = twoRepos({ open: [METEOR, CHRONOS] });
  const stuck = (url, options) => (String(url).includes(PRIVATE) ? (asked.push("private"), new Promise(() => {})) : stub(url, options));
  const env = privateEnv();
  const start = Date.now();
  const first = await builds(stuck, env);
  assert.ok(Date.now() - start < 4500, `${Date.now() - start} ms`);
  assert.deepEqual(first.releases.map((r) => r.tag), [METEOR.tag_name, CHRONOS.tag_name]);
  assert.deepEqual(first.unreachable, ["Supernova"], "and the apps are told why Supernova has none");
  const before = asked.filter((a) => a === "private").length;
  const again = Date.now();
  await builds(stuck, env);
  assert.ok(Date.now() - again < 1000);
  assert.equal(asked.filter((a) => a === "private").length, before);
});

test("private: a Supernova file comes from its repository only, a Meteor file never does, and both need the password", async () => {
  const { stub, asked } = twoRepos({ open: [METEOR], closed: [SUPERNOVA] });
  const ask = (tag, name, headers = authed) => withFetch(stub, () => worker.fetch(call(`/asset?tag=${tag}&name=${name}`, { headers }), privateEnv()));
  const two = await ask(SUPERNOVA.tag_name, "auton-test-hot.package.bin");
  assert.deepEqual([two.status, await two.text()], [200, "slot two"]);
  assert.ok(asked.length && asked.every((a) => a.startsWith(`${PRIVATE}/`)), asked.join(" "));
  asked.length = 0;
  assert.equal((await ask(METEOR.tag_name, "release.json")).status, 200);
  assert.ok(asked.length && asked.every((a) => !a.startsWith(PRIVATE)), asked.join(" "));
  asked.length = 0;
  assert.equal((await ask(SUPERNOVA.tag_name, "auton-test-hot.package.bin", {})).status, 401);
  assert.equal(asked.length, 0);
});

test("the private repository is named once, in wrangler.toml, and is not the public one", async () => {
  const toml = await (await import("node:fs/promises")).readFile(new URL("../wrangler.toml", import.meta.url), "utf8");
  const name = /^BUILDS_REPOSITORY = "([^"]*)"$/m.exec(toml)[1];
  assert.notEqual(name, "Whyater/40217S-Uploader");
  assert.ok(name === "" || /^Whyater\/[\w.-]+$/.test(name), name);
});

/* ---------- the practice page ---------- */

const PAGE_TEXT = "<!doctype html><title>private practice page</title><script>1</script>";
const NEWER_TEXT = `${PAGE_TEXT}<!-- newer -->`;
const PRACTICE = "/practice";
const UPDATED = "2026-12-24T01:46:00.000Z";
const signer = generateKeyPairSync("ed25519");
const stranger = generateKeyPairSync("ed25519");
const publicHex = (pair) => pair.publicKey.export({ type: "spki", format: "der" }).subarray(-32).toString("hex");
const sha = (text) => createHash("sha256").update(text).digest("hex");
const PAGE_SHA = sha(PAGE_TEXT);

function practiceEnv(partners = [], page = PAGE_TEXT) {
  const env = lockedEnv({ PRACTICE_PUBLIC_KEY: publicHex(signer) });
  const { store } = env.MAP;
  if (partners.length) store.set("partners", JSON.stringify({ version: 1, teams: partners }));
  if (page !== null) {
    store.set(`practice/page/${sha(page)}`, page);
    store.set("practice/current", JSON.stringify({ sha256: sha(page), bytes: page.length, updated: UPDATED, previous: null }));
  }
  env.MAP.reads = [];
  env.MAP.get = async (key, type = "text") => {
    if (key.startsWith("practice/")) env.MAP.reads.push(key);
    const value = store.get(key) ?? null;
    if (value === null || type === "text") return value;
    return type === "json" ? JSON.parse(value) : new Blob([value]).stream();
  };
  env.MAP.put = async (key, value) => { store.set(key, typeof value === "string" ? value : new TextDecoder().decode(value)); };
  env.MAP.delete = async (key) => { store.delete(key); };
  return env;
}

// A signed request, the way relay/practice.mjs makes it. `over` changes a header after signing.
function signed(action, sha256 = "", { body, pair = signer, time = Math.floor(Date.now() / 1000), over = {} } = {}) {
  const signature = sign(null, Buffer.from(`scourge-practice-v1\n${action}\n${time}\n${sha256}`), pair.privateKey).toString("hex");
  return call(PRACTICE, { method: "POST", body, headers: {
    "X-Practice-Action": action, "X-Practice-Time": String(time), "X-Practice-Sha256": sha256, "X-Practice-Signature": signature, ...over,
  } });
}

test("practice: without a session nobody gets the page, and the store is not even read", async () => {
  const env = practiceEnv([archive]);
  const old = Math.floor(Date.now() / 1000) - 10;
  const outsiders = {
    "no session": {},
    "a browser with no session": { Accept: "text/html" },
    "a made-up session": { "X-Scourge-Session": `v1.${old + 9999}.${"A".repeat(43)}` },
    "an expired session": { Cookie: await contractCookie(PASSWORD, old) },
    "a session from before the password changed": { Cookie: await contractCookie("another long password", old + 9999) },
    "a session made without the ingest token": { Cookie: await contractCookie(PASSWORD, old + 9999, "") },
    "the uploader password itself": { "X-Scourge-Session": PASSWORD, "X-Team-Code": PASSWORD },
    "the old team code": { "X-Team-Code": TEAM_CODE },
    "the ingest token": { Authorization: "Bearer ingest-1234" },
    "a guessed fingerprint": { "If-None-Match": `"${PAGE_SHA}"` },
    "a made-up signature": { "X-Practice-Action": "status", "X-Practice-Time": String(old), "X-Practice-Signature": "ab".repeat(64) },
  };
  for (const [who, headers] of Object.entries(outsiders)) {
    for (const method of ["GET", "HEAD", "POST", "PUT", "OPTIONS"]) {
      const response = await worker.fetch(call(PRACTICE, { method, headers }), env);
      assert.equal(response.status, 401, `${who}, ${method}`);
      assert.doesNotMatch(await response.text(), /practice/i, who);
      for (const name of ["ETag", "Last-Modified", "Access-Control-Allow-Origin"]) assert.equal(response.headers.get(name), null, `${who}, ${name}`);
    }
  }
  assert.deepEqual(env.MAP.reads, []);
});

test("practice: a partner's password opens nothing, however it is sent", async () => {
  const env = practiceEnv([archive]);
  const code = "archive-pass";
  assert.equal((await partnerMap(env, code)).status, 200, "the partner is a real one");
  for (const headers of [
    { "X-Partner-Code": code }, { "X-Team-Code": code }, { "X-Scourge-Session": code }, { Cookie: `scourge_session=${code}` },
    { Authorization: `Bearer ${code}` }, { "X-Partner-Code": code, Accept: "text/html" },
  ]) {
    assert.equal((await worker.fetch(call(PRACTICE, { headers }), env)).status, 401, JSON.stringify(headers));
  }
  assert.equal((await worker.fetch(call(`${PRACTICE}?code=${code}`), env)).status, 401);
  assert.equal((await login(env, code)).response.status, 401, "and it does not sign in");
  assert.deepEqual(env.MAP.reads, []);
  assert.doesNotMatch(JSON.stringify(await (await partnerMap(env, code)).json()), /practice/i);
});

test("practice: no other address hands the page out", async () => {
  const env = practiceEnv([{ ...archive, build: `../practice/page/${PAGE_SHA}` }]);
  for (const path of ["/practice/", `/practice/page/${PAGE_SHA}`, "/practice.html", "/PRACTICE", "/%70ractice", "//practice", `/map?build=practice/page/${PAGE_SHA}`,
    `/map?build=..%2Fpractice%2Fpage%2F${PAGE_SHA}`, `/map/sim/practice%2Fpage%2F${PAGE_SHA}`, "/asset?tag=practice&name=page", "/download?app=practice"]) {
    for (const headers of [{}, { "X-Partner-Code": "archive-pass" }, authed]) {
      const response = await worker.fetch(call(path, { headers }), env);
      assert.doesNotMatch(await response.text(), /private practice page/, path);
    }
  }
  assert.doesNotMatch(await (await partnerMap(env)).text(), /private practice page/);
  assert.deepEqual(env.MAP.reads, []);
});

test("practice: a team session gets the page, kept by nobody and able to reach nothing", async () => {
  const env = practiceEnv();
  for (const headers of [authed, { Cookie: (await login(env)).cookie }]) {
    const response = await worker.fetch(call(PRACTICE, { headers }), env);
    assert.equal(response.status, 200);
    assert.equal(await response.text(), PAGE_TEXT);
    assert.equal(response.headers.get("Content-Type"), "text/html; charset=utf-8");
    assert.equal(response.headers.get("Cache-Control"), "no-store");
    assert.equal(response.headers.get("ETag"), `"${PAGE_SHA}"`);
    assert.equal(response.headers.get("Last-Modified"), "Thu, 24 Dec 2026 01:46:00 GMT");
    assert.equal(response.headers.get("X-Frame-Options"), "SAMEORIGIN");
    assert.equal(response.headers.get("Access-Control-Allow-Origin"), null);
    const csp = response.headers.get("Content-Security-Policy");
    assert.match(csp, /default-src 'none'/);
    assert.match(csp, /frame-ancestors 'self'/);
    assert.match(csp, /'wasm-unsafe-eval'/);
    assert.doesNotMatch(csp, /https?:|\*|connect-src[^;]*'self'/, "no address to send anything to");
  }
});

test("practice: the page is sent again only when it changed, and a look at its date reads no page", async () => {
  const env = practiceEnv();
  for (const tag of [`"${PAGE_SHA}"`, `W/"${PAGE_SHA}"`, `"other", W/"${PAGE_SHA}"`]) {
    const response = await worker.fetch(call(PRACTICE, { headers: { ...authed, "If-None-Match": tag } }), env);
    assert.deepEqual([response.status, await response.text()], [304, ""], tag);
  }
  const head = await worker.fetch(call(PRACTICE, { method: "HEAD", headers: authed }), env);
  assert.deepEqual([head.status, await head.text(), head.headers.get("Last-Modified")], [200, "", "Thu, 24 Dec 2026 01:46:00 GMT"]);
  assert.ok(env.MAP.reads.every((key) => key === "practice/current"));
  assert.equal((await worker.fetch(call(PRACTICE, { headers: { ...authed, "If-None-Match": '"older"' } }), env)).status, 200);
});

test("practice: nothing published is a 404, a page still on its way a 503, and a session can't change anything", async () => {
  assert.equal((await worker.fetch(call(PRACTICE, { headers: authed }), practiceEnv([], null))).status, 404);
  const early = practiceEnv();
  early.MAP.store.delete(`practice/page/${PAGE_SHA}`);
  assert.equal((await worker.fetch(call(PRACTICE, { headers: authed }), early)).status, 503);
  for (const method of ["POST", "PUT", "DELETE"]) {
    const env = practiceEnv();
    const before = JSON.stringify([...env.MAP.store]);
    assert.equal((await worker.fetch(call(PRACTICE, { method, headers: authed, body: "x" }), env)).status, 405, method);
    assert.equal(JSON.stringify([...env.MAP.store]), before);
  }
});

test("practice: only the right key changes the page, and only for what it signed", async () => {
  const env = practiceEnv();
  const before = JSON.stringify([...env.MAP.store]);
  const now = Math.floor(Date.now() / 1000);
  const next = sha(NEWER_TEXT);
  const refused = {
    "another key": signed("publish", next, { body: NEWER_TEXT, pair: stranger }),
    "another key, with a team session": signed("publish", next, { body: NEWER_TEXT, pair: stranger, over: authed }),
    "signed too long ago": signed("publish", next, { body: NEWER_TEXT, time: now - 400 }),
    "signed for later": signed("publish", next, { body: NEWER_TEXT, time: now + 400 }),
    "signed for a look, used to publish": signed("status", next, { body: NEWER_TEXT, over: { "X-Practice-Action": "publish" } }),
    "signed for another page": signed("publish", PAGE_SHA, { body: NEWER_TEXT, over: { "X-Practice-Sha256": next } }),
    "signed for another time": signed("off", "", { over: { "X-Practice-Time": String(now - 1) } }),
    "half a signature": signed("off", "", { over: { "X-Practice-Signature": "ab" } }),
    "no signature text": signed("off", "", { over: { "X-Practice-Signature": "" } }),
  };
  for (const [what, request] of Object.entries(refused)) assert.equal((await worker.fetch(request, env)).status, 401, what);
  assert.equal((await worker.fetch(signed("publish", next, { body: PAGE_TEXT }), env)).status, 400, "another body than the one that was signed");
  assert.equal((await worker.fetch(signed("erase", next), env)).status, 400);
  assert.equal(JSON.stringify([...env.MAP.store]), before);
  const own = { ...practiceEnv(), PRACTICE_PUBLIC_KEY: undefined };
  assert.equal((await worker.fetch(signed("off"), own)).status, 401, "the key in the code is not this test's");
});

test("practice: publish, back and off, with only the last two pages kept", async () => {
  const env = practiceEnv([], null);
  const say = async (request) => { const r = await worker.fetch(request, env); assert.equal(r.status, 200); return (await r.json()).current; };
  const see = async () => { const r = await worker.fetch(call(PRACTICE, { headers: authed }), env); return r.status === 200 ? r.text() : r.status; };
  const publish = (text) => signed("publish", sha(text), { body: text });
  assert.equal(await say(signed("status")), null);
  assert.equal((await say(publish(PAGE_TEXT))).previous, null);
  assert.equal(await see(), PAGE_TEXT);
  const second = await say(publish(NEWER_TEXT));
  assert.deepEqual([second.sha256, second.bytes, second.previous.sha256], [sha(NEWER_TEXT), NEWER_TEXT.length, PAGE_SHA]);
  assert.equal(await see(), NEWER_TEXT);
  assert.deepEqual(await say(publish(NEWER_TEXT)), second, "the same page again changes nothing, so back still works");
  const back = await say(signed("back", PAGE_SHA));
  assert.deepEqual([back.sha256, back.previous.sha256], [PAGE_SHA, sha(NEWER_TEXT)]);
  assert.equal(await see(), PAGE_TEXT);
  assert.deepEqual(await say(signed("back", PAGE_SHA)), back, "asked twice, it does not swing forward again");
  assert.equal((await worker.fetch(signed("back", sha("never published")), env)).status, 409);
  await say(publish("third"));
  assert.deepEqual([...env.MAP.store.keys()].filter((k) => k.startsWith("practice/page/")).sort(), [`practice/page/${PAGE_SHA}`, `practice/page/${sha("third")}`].sort());
  assert.equal(await say(signed("off")), null);
  assert.equal(await see(), 404);
});

test("practice: a page that is too big is refused, by header and by size", async () => {
  const env = practiceEnv();
  const big = "x".repeat(20_000_001);
  assert.equal((await worker.fetch(signed("publish", sha(big), { body: big }), env)).status, 413);
  assert.equal((await worker.fetch(signed("publish", PAGE_SHA, { body: "x", over: { "Content-Length": "20000001" } }), env)).status, 413);
});

/* ---------- simulated runs ---------- */

test("results: a practice run is filed as simulated, never as the robot's", async () => {
  const filed = [];
  const stub = async (url, options) => { filed.push(JSON.parse(options.body)); return Response.json({ number: 240 + filed.length, labels: (filed.at(-1).labels ?? []).map((name) => ({ name })) }, { status: 201 }); };
  const title = "Practice run 2026-12-24 (simulated)";
  const first = "Uploader 1.15.0, SIMULATED practice, not a robot, UTC 2026-12-24T23:00:00Z";
  const send = (fields, headers = { ...authed, "X-Scourge-Client": "mac-uploader 1.15.0" }) => withFetch(stub, () => worker.fetch(call("/results", { method: "POST", headers, body: JSON.stringify(fields) }), lockedEnv()));
  const ok = await send({ title, body: `${first}\n\nFILE run.json\nabc` });
  assert.deepEqual([ok.status, await ok.json()], [201, { ok: true, issues: [241], on_map: false }]);
  assert.deepEqual([filed[0].title, filed[0].labels], [title, ["simulated"]]);
  // A long one is split, and every part says so.
  const long = await send({ title, body: `${first}\n\n${"x".repeat(76).concat("\n").repeat(1500)}` });
  assert.equal(long.status, 201);
  assert.ok(filed.length >= 3 && filed.slice(1).every((i) => i.title.startsWith(title) && i.body.startsWith(first) && i.labels.join() === "simulated"));
  const before = filed.length;
  assert.equal((await send({ title, body: "Uploader 1.15.0, tester build 9\n\nabc" })).status, 400, "the title alone");
  assert.equal((await send({ title: "Robot data 2026-12-24", body: `${first}\n\nabc` })).status, 400, "simulated data under the robot's title");
  assert.equal((await send({ title: "Practice run 2026-12-24", body: `${first}\n\nabc` })).status, 400);
  assert.equal((await send({ title, body: `${first}\n\nabc` }, { "X-Scourge-Client": "x", "X-Partner-Code": "archive-pass" })).status, 401, "no session");
  assert.equal(filed.length, before);
  const robot = await send({ title: "Robot data 2026-12-24", body: "Uploader 1.15.0, tester build 9\n\nR,1,2" });
  assert.deepEqual([(await robot.json()).on_map, filed.at(-1).labels], [true, ["team"]], "the robot's own results as before");
});
