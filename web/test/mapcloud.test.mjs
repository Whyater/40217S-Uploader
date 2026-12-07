import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mapUrl, cleanResponse, syncCloud, describe, buildLabel, whenText, sendPlan, acceptPlanSend, replyToPlanPage } from '../mapcloud.js';

const SIM = { schema: 1, tag: 'build-70-abc1234', build: 70, routes: [{ id: 'awp-L', samples: [], events: [] }] };
const REC = { generated: '2026-10-30T23:00:00Z', routes: [], sessions: [] };
const GOOD = { ok: true, sim: SIM, recorded: REC, recorded_updated: '2026-10-30T23:01:00Z', sim_is_latest: false };

// In-memory store with the same three calls as mapstore.js.
function memStore(initial = null) {
  let row = initial;
  const calls = { save: 0, clear: 0 };
  return {
    calls,
    get row() { return row; },
    async loadCloud() { return row ? { ...row } : null; },
    async saveCloud(r) { calls.save += 1; row = { ...r }; },
    async clearCloud() { calls.clear += 1; row = null; },
  };
}

// A fetch that answers /map and /plans, and records every call.
function fakeFetch({ map = () => new Response(JSON.stringify(GOOD)) } = {}) {
  const calls = [];
  const fn = async (url, init = {}) => {
    calls.push({ url: String(url), init });
    return map(url, init);
  };
  fn.calls = calls;
  return fn;
}

test('mapUrl is a relative URL that names the build, or asks for the latest when none is downloaded', () => {
  assert.equal(mapUrl('build-70-abc1234'), '/map?build=build-70-abc1234');
  assert.equal(mapUrl('a b&c'), '/map?build=a%20b%26c');
  assert.equal(mapUrl(null), '/map');
});

test('a good download is cached without any code, and rides on the session cookie', async () => {
  const store = memStore();
  const f = fakeFetch();
  const r = await syncCloud({ store, fetchFn: f, tag: 'build-70-abc1234', now: () => 5000 });
  assert.equal(r.status, 'fresh');
  assert.equal(r.fetched, 5000);
  assert.equal(r.response.sim.tag, 'build-70-abc1234');
  assert.equal(r.response.recorded.generated, REC.generated);
  assert.equal(f.calls.length, 1, 'no manifest lookup, no outside address');
  const [call] = f.calls;
  assert.equal(call.url, '/map?build=build-70-abc1234');
  assert.equal(call.init.credentials, 'same-origin');
  assert.equal(Object.keys(call.init.headers || {}).some((h) => /team-code/i.test(h)), false, 'no team code header');
  assert.deepEqual(Object.keys(store.row).sort(), ['fetched', 'response', 'tag']);
  assert.equal(store.row.fetched, 5000);
  assert.equal(store.row.response.sim.tag, 'build-70-abc1234');
});

test('no build downloaded asks for the latest', async () => {
  const f = fakeFetch();
  await syncCloud({ store: memStore(), fetchFn: f, tag: null });
  assert.equal(f.calls[0].url, '/map');
});

test('a 401 clears the saved data and says the session ended', async () => {
  const store = memStore({ fetched: 1, response: cleanResponse(GOOD) });
  const f = fakeFetch({ map: () => new Response('{"ok":false,"error":"sign in"}', { status: 401 }) });
  const r = await syncCloud({ store, fetchFn: f });
  assert.equal(r.status, 'unauthorized');
  assert.equal(r.response, null);
  assert.equal(store.row, null);
  assert.equal(store.calls.clear, 1);
  assert.match(describe(r).notices[0].text, /signed out/);
});

test('offline with a saved download shows it', async () => {
  const saved = cleanResponse(GOOD);
  const store = memStore({ fetched: 1000, response: saved });
  const f = async () => { throw new TypeError('Failed to fetch'); };
  const r = await syncCloud({ store, fetchFn: f });
  assert.equal(r.status, 'offline');
  assert.equal(r.reason, 'network');
  assert.equal(r.fetched, 1000);
  assert.equal(r.response.sim.tag, 'build-70-abc1234');
  assert.equal(store.calls.save, 0, 'a failed download does not overwrite the saved one');
  const d = describe(r, 'build-70-abc1234', 'en-US');
  assert.equal(d.notices[0].text, `Offline, showing data from ${whenText(1000, 'en-US')}`);
});

test('offline with nothing saved gives the empty state', async () => {
  const r = await syncCloud({ store: memStore(), fetchFn: async () => { throw new TypeError('Failed to fetch'); } });
  assert.equal(r.status, 'offline-empty');
  assert.equal(r.response, null);
});

test('server trouble keeps the saved data and says so', async () => {
  const store = memStore({ fetched: 7, response: cleanResponse(GOOD) });
  for (const map of [() => new Response('boom', { status: 500 }), () => new Response('<html>Sign in</html>'), () => new Response('{"ok":false}')]) {
    const r = await syncCloud({ store, fetchFn: fakeFetch({ map }) });
    assert.equal(r.status, 'offline');
    assert.equal(r.reason, 'server');
    assert.equal(r.fetched, 7);
  }
  assert.match(describe({ status: 'offline', reason: 'server', fetched: 7 }).notices[0].text, /^Couldn't reach the map service\. Showing data from /);
});

test('a hanging request is cut off instead of blocking the map', async () => {
  const f = (url, init) => new Promise((_, reject) => { init.signal.addEventListener('abort', () => reject(new Error('aborted'))); });
  const r = await syncCloud({ store: memStore(), fetchFn: f, timeoutMs: 10 });
  assert.equal(r.status, 'offline-empty');
});

test('a store that cannot save does not lose the fresh download', async () => {
  const store = memStore();
  store.saveCloud = async () => { throw new Error('quota'); };
  const r = await syncCloud({ store, fetchFn: fakeFetch() });
  assert.equal(r.status, 'fresh');
  assert.equal(r.response.sim.tag, 'build-70-abc1234');
});

test('cleanResponse keeps only what the page uses', () => {
  const r = cleanResponse({ ok: true, sim: [], recorded: 'x', extra: 1, sim_is_latest: 'yes' });
  assert.deepEqual(r, { sim: null, recorded: null, recorded_updated: null, sim_is_latest: false });
  assert.deepEqual(cleanResponse(null), r);
});

test('words: build label, fresh and saved lines', () => {
  assert.equal(buildLabel('build-70-abc1234'), 'Build 70');
  assert.equal(buildLabel(null), '');
  assert.match(describe({ status: 'fresh', fetched: 1000 }, 'build-70-abc1234').detail, /^Build 70, updated /);
  assert.match(describe({ status: 'cached', fetched: 1000 }, null).detail, /^Latest build, saved /);
  assert.deepEqual(describe({ status: 'something-else' }).notices, []);
  assert.match(describe({ status: 'offline-empty', reason: 'network' }).notices[0].text, /^Offline, and nothing is saved/);
});

/* ---------- proposed auto plans ---------- */

const PLAN = { schema: 1, kind: 'proposed-auto-plan', name: 'Left 2 goal', side: 'L', note: '', build: null, lines: [{ points: [[0, 0], [3, 4]] }] };
const SENT = 'Sent as a proposed plan. No robot code changed.';
const SIGNED_OUT = 'You were signed out. Sign in again, then send the plan again.';
const OFFLINE = "Couldn't reach the internet. Your drawing is still here, send it when you're online.";

test('sendPlan posts the plan to /plans with the cookie and the client header, and no team code', async () => {
  const f = fakeFetch({ map: () => new Response('{"ok":true,"issue":12}', { status: 201 }) });
  const r = await sendPlan({ plan: PLAN, fetchFn: f });
  assert.deepEqual(r, { ok: true, message: SENT, unauthorized: false });
  const [call] = f.calls;
  assert.equal(call.url, '/plans');
  assert.equal(call.init.method, 'POST');
  assert.equal(call.init.credentials, 'same-origin');
  assert.match(call.init.headers['X-Scourge-Client'], /^web-uploader /);
  assert.equal(call.init.headers['Content-Type'], 'application/json');
  assert.equal(Object.keys(call.init.headers).some((h) => /team-code/i.test(h)), false);
  assert.deepEqual(JSON.parse(call.init.body), PLAN);
});

test('sendPlan: a 401 says unauthorized with the exact text', async () => {
  const f = fakeFetch({ map: () => new Response('{"ok":false,"error":"sign in"}', { status: 401 }) });
  const r = await sendPlan({ plan: PLAN, fetchFn: f });
  assert.deepEqual(r, { ok: false, message: SIGNED_OUT, unauthorized: true });
});

test('sendPlan: no connection keeps the drawing, and nothing else is unauthorized', async () => {
  const f = async () => { throw new TypeError('Failed to fetch'); };
  assert.deepEqual(await sendPlan({ plan: PLAN, fetchFn: f }), { ok: false, message: OFFLINE, unauthorized: false });
});

test('sendPlan: a request that hangs counts as no connection', async () => {
  const f = (url, init) => new Promise((_, reject) => { init.signal.addEventListener('abort', () => reject(new Error('aborted'))); });
  const r = await sendPlan({ plan: PLAN, fetchFn: f, timeoutMs: 10 });
  assert.equal(r.message, OFFLINE);
});

test('sendPlan: anything else names the problem and keeps the drawing', async () => {
  const cases = [
    [() => new Response('{"ok":false,"error":"too many sends, try again in a minute"}', { status: 429 }), 'too many sends, try again in a minute'],
    [() => new Response('{"ok":false,"error":"GitHub answered 500"}', { status: 502 }), 'GitHub answered 500'],
    [() => new Response('{"ok":false,"error":"invalid plan"}', { status: 400 }), 'invalid plan'],
    [() => new Response('<html>Bad gateway</html>', { status: 503 }), 'the server answered 503'],
    [() => new Response('<html>Sign in</html>', { status: 200 }), 'the server gave an unexpected answer'],
    [() => new Response('{"ok":false}', { status: 200 }), 'the server gave an unexpected answer'],
  ];
  for (const [map, detail] of cases) {
    const r = await sendPlan({ plan: PLAN, fetchFn: fakeFetch({ map }) });
    assert.deepEqual(r, { ok: false, message: `The plan didn't send (${detail}). Your drawing is still here.`, unauthorized: false });
  }
});

test('sendPlan: a plan that cannot be turned into JSON does not throw', async () => {
  const loop = {};
  loop.self = loop;
  const f = fakeFetch();
  const r = await sendPlan({ plan: loop, fetchFn: f });
  assert.equal(r.ok, false);
  assert.equal(f.calls.length, 0);
});

test('acceptPlanSend takes only our own frame and origin, and the right shape', () => {
  const frame = {};
  const data = { type: 'scourge-plan-send', id: 'p1', plan: PLAN };
  const origin = 'https://whyater.github.io';
  assert.deepEqual(acceptPlanSend({ source: frame, origin, data }, frame, origin), { id: 'p1', plan: PLAN });
  assert.deepEqual(acceptPlanSend({ source: frame, origin, data: { ...data, id: 3 } }, frame, origin), { id: 3, plan: PLAN });
  assert.equal(acceptPlanSend({ source: {}, origin, data }, frame, origin), null, 'another window');
  assert.equal(acceptPlanSend({ source: frame, origin: 'https://evil.example', data }, frame, origin), null, 'another origin');
  assert.equal(acceptPlanSend({ source: null, origin, data }, null, origin), null, 'no frame yet, no source');
  assert.equal(acceptPlanSend({ source: frame, origin, data: { ...data, type: 'scourge-map' } }, frame, origin), null);
  assert.equal(acceptPlanSend({ source: frame, origin, data: { ...data, plan: 'x' } }, frame, origin), null);
  assert.equal(acceptPlanSend({ source: frame, origin, data: { ...data, id: {} } }, frame, origin), null);
  assert.equal(acceptPlanSend({ source: frame, origin, data: null }, frame, origin), null);
});

test('replyToPlanPage uses the page API, and a message when the API is missing or fails', () => {
  const origin = 'https://whyater.github.io';
  const reply = { id: 'p1', ok: true, message: SENT };
  const posted = [];
  const postMessage = (msg, to) => posted.push({ msg, to });

  const results = [];
  replyToPlanPage({ ScourgeMap: { planResult: (r) => results.push(r) }, postMessage }, origin, reply);
  assert.deepEqual(results, [reply]);
  assert.equal(posted.length, 0);

  const expected = { msg: { type: 'scourge-plan-result', ...reply }, to: origin };
  replyToPlanPage({ postMessage }, origin, reply);
  assert.deepEqual(posted, [expected]);

  posted.length = 0;
  replyToPlanPage({ ScourgeMap: { planResult: () => { throw new Error('page broke'); } }, postMessage }, origin, reply);
  assert.deepEqual(posted, [expected]);

  // A frame on another origin throws on the property read. The message still goes.
  posted.length = 0;
  const crossOrigin = { get ScourgeMap() { throw new Error('blocked'); }, postMessage };
  replyToPlanPage(crossOrigin, origin, reply);
  assert.deepEqual(posted, [expected]);

  assert.doesNotThrow(() => replyToPlanPage(null, origin, reply));
});
