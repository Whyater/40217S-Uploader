import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";
import worker, { RateLimiter, makeLimiter } from "../src/index.js";

// Throwaway test passwords.
const PASSWORD = "uploader-pass-77";
const ORIGIN = "https://relay.example";

// ctx.storage's get and put, on a Map.
function fakeStorage() {
  const data = new Map();
  return { data, get: async (key) => structuredClone(data.get(key)), put: async (key, value) => { data.set(key, structuredClone(value)); } };
}

const newLimiter = () => new RateLimiter({ storage: fakeStorage() }, {});

async function withClock(start, action) {
  const original = Date.now;
  const clock = { now: start };
  Date.now = () => clock.now;
  try {
    return await action(clock);
  } finally {
    Date.now = original;
  }
}

// A RATE_DO namespace that keeps one real RateLimiter per name, each with its own storage, like Cloudflare does.
function realNamespace() {
  const objects = new Map();
  return {
    objects,
    idFromName: (name) => ({ name }),
    get: (id) => {
      if (!objects.has(id.name)) objects.set(id.name, newLimiter());
      const object = objects.get(id.name);
      return { hit: (limit, period) => object.hit(limit, period) };
    },
  };
}

const downNamespace = () => ({
  idFromName: (name) => name,
  get: () => ({ hit: async () => { throw new Error("Durable Object unavailable"); } }),
});

test("RateLimiter: 10 calls pass, the 11th fails, and every call counts", async () => {
  await withClock(1_000_000, async () => {
    const limiter = newLimiter();
    for (let i = 1; i <= 10; i += 1) assert.deepEqual(await limiter.hit(10, 60), { success: true, count: i });
    assert.deepEqual(await limiter.hit(10, 60), { success: false, count: 11 });
    assert.deepEqual(await limiter.hit(10, 60), { success: false, count: 12 });
  });
});

test("RateLimiter: the window is fixed and starts over once the period is up", async () => {
  await withClock(1_000_000, async (clock) => {
    const limiter = newLimiter();
    for (let i = 0; i < 11; i += 1) await limiter.hit(10, 60);
    clock.now += 59_999;
    assert.equal((await limiter.hit(10, 60)).success, false, "still inside the minute");
    clock.now += 1;
    assert.deepEqual(await limiter.hit(10, 60), { success: true, count: 1 }, "a new minute");
    clock.now -= 5_000;
    assert.deepEqual(await limiter.hit(10, 60), { success: true, count: 1 }, "a clock that went backward starts a new window");
  });
});

test("RateLimiter: the count is in storage, so a fresh instance on the same storage keeps it", async () => {
  await withClock(1_000_000, async () => {
    const storage = fakeStorage();
    for (let i = 0; i < 10; i += 1) await new RateLimiter({ storage }, {}).hit(10, 60);
    assert.deepEqual(await new RateLimiter({ storage }, {}).hit(10, 60), { success: false, count: 11 });
  });
});

test("RateLimiter refuses a nonsense limit instead of allowing", async () => {
  for (const [limit, period] of [[undefined, 60], [1.5, 60], [-1, 60], [10, 0], [10, undefined]]) {
    await assert.rejects(newLimiter().hit(limit, period), /bad limit/, `${limit} ${period}`);
  }
});

test("makeLimiter: one object per limiter name and key, with the limit and period passed through", async () => {
  const seen = [];
  const env = {
    RATE_DO: {
      idFromName: (name) => `id:${name}`,
      get: (id) => ({ hit: async (limit, period) => { seen.push([id, limit, period]); return { success: true, count: 1 }; } }),
    },
  };
  assert.deepEqual(await makeLimiter(env, "LIMITER_LOGIN", 10, 60).limit({ key: "login:1.2.3.4" }), { success: true });
  assert.deepEqual(seen, [["id:LIMITER_LOGIN|login:1.2.3.4", 10, 60]]);

  const real = { RATE_DO: realNamespace() };
  const login = makeLimiter(real, "LIMITER_LOGIN", 10, 60);
  for (let i = 0; i < 10; i += 1) assert.equal((await login.limit({ key: "login:a" })).success, true);
  assert.equal((await login.limit({ key: "login:a" })).success, false);
  assert.equal((await login.limit({ key: "login:b" })).success, true, "another key is its own count");
  assert.equal((await makeLimiter(real, "LIMITER_READ", 30, 60).limit({ key: "login:a" })).success, true, "another limiter is its own count");
});

test("makeLimiter: an unreachable Durable Object refuses, it never allows", async () => {
  assert.deepEqual(await makeLimiter({ RATE_DO: downNamespace() }, "LIMITER_LOGIN", 10, 60).limit({ key: "k" }), { success: false, unavailable: true });
  const throwsOnGet = { RATE_DO: { idFromName: () => { throw new Error("no"); }, get: () => null } };
  assert.deepEqual(await makeLimiter(throwsOnGet, "LIMITER", 10, 60).limit({ key: "k" }), { success: false, unavailable: true });
});

/* ---------- through the Worker ---------- */

function fakeKv(values = {}) {
  const store = new Map(Object.entries(values));
  return { store, get: async (key) => store.get(key) ?? null, put: async (key, value) => { store.set(key, value); } };
}

// Lockdown with only RATE_DO for limits: no [[ratelimits]] bindings at all.
function doEnv(namespace = realNamespace()) {
  return {
    UPLOADER_PASSWORD: PASSWORD, TEAM_CODE: "code-1234", INGEST_TOKEN: "ingest-1234", GITHUB_TOKEN: "gh-token",
    RATE_DO: namespace, MAP: fakeKv({ partners: JSON.stringify({ version: 1, teams: [] }) }),
  };
}

const login = (env, code, ip = "203.0.113.9") => worker.fetch(new Request(`${ORIGIN}/login`, {
  method: "POST", headers: { "CF-Connecting-IP": ip }, body: JSON.stringify({ code }),
}), env);

test("with RATE_DO, the 11th sign-in from one address in a minute is 429, counted by the Durable Object", async () => {
  const env = doEnv();
  for (let i = 0; i < 10; i += 1) assert.equal((await login(env, `guess-${i}`)).status, 401, `guess ${i}`);
  const eleventh = await login(env, PASSWORD);
  assert.equal(eleventh.status, 429, "even the right password");
  assert.deepEqual(await eleventh.json(), { ok: false, error: "too many tries" });
  assert.equal((await login(env, PASSWORD, "203.0.113.10")).status, 200, "another address is not affected");
  const names = [...env.RATE_DO.objects.keys()].sort();
  assert.deepEqual(names, ["LIMITER_LOGIN_ALL|login:all", "LIMITER_LOGIN|login:203.0.113.10", "LIMITER_LOGIN|login:203.0.113.9"]);
});

test("with RATE_DO, the 31st partner password from one address is 429", async () => {
  const env = doEnv();
  const from = () => worker.fetch(new Request(`${ORIGIN}/partner/map`, { headers: { "X-Partner-Code": "nope-nope", "CF-Connecting-IP": "192.0.2.7" } }), env);
  for (let i = 0; i < 30; i += 1) assert.equal((await from()).status, 401);
  assert.equal((await from()).status, 429);
  assert.ok(env.RATE_DO.objects.has("LIMITER_READ|partner:192.0.2.7"));
});

test("an unreachable Durable Object answers 503 at sign-in and on partner routes, never letting an attempt through", async () => {
  const env = doEnv();
  const session = (await (await login(env, PASSWORD)).json()).session;
  env.RATE_DO = downNamespace();
  let bodyRead = false;
  const watched = new (class extends Request {
    text() { bodyRead = true; return super.text(); }
  })(`${ORIGIN}/login`, { method: "POST", body: JSON.stringify({ code: PASSWORD }) });
  const signIn = await worker.fetch(watched, env);
  assert.equal(signIn.status, 503);
  assert.deepEqual(await signIn.json(), { ok: false, error: "try again" });
  assert.equal(signIn.headers.get("Set-Cookie"), null);
  assert.equal(bodyRead, false, "the password is never read");
  const partner = await worker.fetch(new Request(`${ORIGIN}/partner/map`, { headers: { "X-Partner-Code": "x" } }), env);
  assert.equal(partner.status, 503);
  assert.deepEqual(await partner.json(), { ok: false, error: "try again" });
  const change = await worker.fetch(new Request(`${ORIGIN}/partners`, {
    method: "POST", headers: { "X-Scourge-Session": session, "X-Scourge-Client": "x" }, body: JSON.stringify({ name: "B", code: "partner-pass", build: "latest" }),
  }), env);
  assert.equal(change.status, 503);
  assert.equal(env.MAP.store.get("partners"), JSON.stringify({ version: 1, teams: [] }), "nothing saved");
});

test("lockdown needs RATE_DO: the old rate limit bindings alone answer 500", async () => {
  const open = { limit: async () => ({ success: true }) };
  const env = { ...doEnv(), RATE_DO: undefined, LIMITER: open, LIMITER_READ: open, LIMITER_LOGIN: open, LIMITER_LOGIN_ALL: open };
  const response = await login(env, PASSWORD);
  assert.equal(response.status, 500);
  assert.deepEqual(await response.json(), { ok: false, error: "not configured" });
});

test("wrangler.toml binds RATE_DO to RateLimiter with a SQLite migration", async () => {
  const toml = await readFile(new URL("../wrangler.toml", import.meta.url), "utf8");
  assert.match(toml, /\[\[durable_objects\.bindings\]\]\s*\nname = "RATE_DO"\s*\nclass_name = "RateLimiter"/);
  assert.match(toml, /\[\[migrations\]\]\s*\ntag = "v1"\s*\nnew_sqlite_classes = \["RateLimiter"\]/);
});

test("one address can't use up the global sign-in count: refused tries never reach login:all", async () => {
  const env = doEnv();
  for (let i = 0; i < 61; i += 1) await login(env, `guess-${i}`, "203.0.113.9");
  assert.equal((await login(env, PASSWORD, "198.51.100.20")).status, 200, "another IPv4 address still signs in");
  const v6 = doEnv();
  for (let i = 0; i < 61; i += 1) await login(v6, `guess-${i}`, `2001:db8:1:${i}::1`);
  assert.equal((await login(v6, PASSWORD, "2001:db8:2::1")).status, 200, "another /48 still signs in");
  const global = async (e) => (await e.RATE_DO.get(e.RATE_DO.idFromName("LIMITER_LOGIN_ALL|login:all")).hit(1000, 60)).count - 1;
  assert.equal(await global(env), 11, "10 from the busy address plus the one sign-in");
  assert.equal(await global(v6), 11, "10 from the busy /48 plus the one sign-in");
});

test("/results, /plans and the unlocked /map count an IPv6 address as its /64", async () => {
  const keys = [];
  const recorder = { limit: async ({ key }) => { keys.push(key); return { success: false }; } };
  const env = { TEAM_CODE: "code-1234", LIMITER: recorder, LIMITER_READ: recorder };
  const headers = { "CF-Connecting-IP": "2001:db8:1:2:3:4:5:6", "X-Scourge-Client": "x", "X-Team-Code": "code-1234" };
  for (const [method, path] of [["POST", "/results"], ["POST", "/plans"], ["GET", "/map"]]) {
    const response = await worker.fetch(new Request(`${ORIGIN}${path}`, { method, headers, body: method === "POST" ? "{}" : undefined }), env);
    assert.equal(response.status, 429, path);
  }
  assert.deepEqual(keys, ["2001:db8:1:2::/64", "2001:db8:1:2::/64", "2001:db8:1:2::/64"]);
  keys.length = 0;
  await worker.fetch(new Request(`${ORIGIN}/results`, { method: "POST", headers: { ...headers, "CF-Connecting-IP": "192.0.2.4" }, body: "{}" }), env);
  assert.deepEqual(keys, ["192.0.2.4"], "IPv4 keys are unchanged");
});
