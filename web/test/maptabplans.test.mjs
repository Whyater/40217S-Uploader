// Runs the real maptab.js against a stand-in page, to check the wiring around
// sendPlan: which messages count, what a 401 clears, and that the panel comes back.
import { test, before, afterEach } from 'node:test';
import assert from 'node:assert/strict';
import { setLoginHandler } from '../net.js';

const ORIGIN = 'https://whyater.github.io';
const PLAN = { schema: 1, kind: 'proposed-auto-plan', name: 'Left 2 goal', side: 'L', note: '', build: null, lines: [{ points: [[0, 0], [3, 4]] }] };

function element() {
  return {
    hidden: false, disabled: false, textContent: '', value: '', dataset: {}, style: {}, files: [], tabIndex: 0,
    addEventListener() {}, setAttribute() {}, appendChild() {}, append() {}, focus() {}, click() {},
    querySelectorAll: () => [],
  };
}

const elements = new Map();
const handlers = [];
const frame = { replies: [], posted: [] };
let store;
let plansAnswer;
let plansCalls = [];
const loginTrips = [];

before(async () => {
  globalThis.document = {
    getElementById(id) {
      if (!elements.has(id)) elements.set(id, element());
      return elements.get(id);
    },
    querySelectorAll: () => [],
    createElement: element,
    createElementNS: element,
  };
  globalThis.window = {
    addEventListener: (type, fn) => { if (type === 'message') handlers.push(fn); },
    scrollTo() {},
  };
  globalThis.location = { origin: ORIGIN, pathname: '/', search: '?x=1' };
  setLoginHandler((u) => loginTrips.push(u));
  globalThis.localStorage = { getItem: () => 'map', setItem() {} };
  globalThis.fetch = async (url, init = {}) => {
    assert.ok(String(url).startsWith('/'), `relative URL only: ${url}`);
    assert.equal(init.credentials, 'same-origin');
    if (String(url) === '/plans') {
      plansCalls.push({ url: String(url), init });
      return plansAnswer();
    }
    return new Response(JSON.stringify({ ok: true, sim: null, recorded: null, recorded_updated: null, sim_is_latest: true }));
  };
  // No indexedDB here, so mapstore.js keeps everything in memory. The test shares that instance with maptab.js.
  store = await import('../mapstore.js');
  elements.set('map-frame', { ...element(), contentWindow: {
    ScourgeMap: { load() {}, planResult: (r) => frame.replies.push(r) },
    postMessage: (m) => frame.posted.push(m),
  } });
  await import('../maptab.js');
});

afterEach(() => {
  frame.replies.length = 0;
  frame.posted.length = 0;
  plansCalls = [];
  loginTrips.length = 0;
});

function dispatch(event) {
  for (const fn of handlers) fn(event);
}

const frameWindow = () => elements.get('map-frame').contentWindow;
const planMessage = (id) => ({ source: frameWindow(), origin: ORIGIN, data: { type: 'scourge-plan-send', id, plan: PLAN } });
const flush = () => new Promise((resolve) => { setTimeout(resolve, 20); });

async function replyFor(event) {
  dispatch(event);
  for (let i = 0; i < 100 && frame.replies.length === 0; i += 1) await flush();
  return frame.replies[0];
}

test('a send from another window or origin is ignored', async () => {
  plansAnswer = () => new Response('{"ok":true,"issue":1}', { status: 201 });
  dispatch({ ...planMessage('x'), source: {} });
  dispatch({ ...planMessage('y'), origin: 'https://evil.example' });
  await flush();
  assert.equal(plansCalls.length, 0);
  assert.equal(frame.replies.length, 0);
});

test('a good send answers the page by its id, with the cookie and the client header and no code', async () => {
  plansAnswer = () => new Response('{"ok":true,"issue":1}', { status: 201 });
  const reply = await replyFor(planMessage('good'));
  assert.deepEqual(reply, { id: 'good', ok: true, message: 'Sent as a proposed plan. No robot code changed.' });
  const [call] = plansCalls;
  assert.match(call.init.headers['X-Scourge-Client'], /^web-uploader /);
  assert.equal(Object.keys(call.init.headers).some((h) => /team-code/i.test(h)), false);
  assert.equal(loginTrips.length, 0);
});

test('a failed send answers the page and does not sign anyone out', async () => {
  plansAnswer = () => new Response('{"ok":false,"error":"GitHub answered 500"}', { status: 502 });
  const reply = await replyFor(planMessage('fail'));
  assert.equal(reply.ok, false);
  assert.equal(loginTrips.length, 0);
});

test('a 401 sends the page to sign in, comes back to this page, and still answers the drawing page', async () => {
  plansAnswer = () => new Response('{"ok":false,"error":"sign in"}', { status: 401 });
  const reply = await replyFor(planMessage('stale'));
  assert.deepEqual(reply, { id: 'stale', ok: false, message: 'You were signed out. Sign in again, then send the plan again.' });
  assert.deepEqual(loginTrips, ['/login?next=%2F%3Fx%3D1']);
});
