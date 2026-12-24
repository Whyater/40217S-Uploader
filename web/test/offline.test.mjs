// The offline copy (sw.js): page, scripts and styles come from one version, all of them or none, whatever a bad
// connection lets through. And a page and an app.js of two versions, from a device that got them before this rule.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { join } from 'node:path';

const ROOT = fileURLToPath(new URL('..', import.meta.url));
const read = (n) => readFileSync(join(ROOT, n), 'utf8');
const ORIGIN = 'https://x.example';

class FakeCaches {
  constructor() { this.all = new Map(); }
  async open(name) {
    if (!this.all.has(name)) this.all.set(name, new Map());
    const map = this.all.get(name);
    const key = (r) => new URL(typeof r === 'string' ? r : r.url, `${ORIGIN}/`).pathname;
    return {
      put: async (r, res) => {
        if (this.full && key(r) === '/protocol/upload.js') throw new Error('QuotaExceededError');
        this.puts = (this.puts || 0) + 1;
        map.set(key(r), { body: await res.text(), headers: [...res.headers] });
      },
      match: async (r) => { const hit = map.get(key(r)); return hit && new Response(hit.body, { headers: hit.headers }); },
      keys: async () => [...map.keys()].map((k) => new Request(ORIGIN + k)),
    };
  }
  async keys() { return [...this.all.keys()]; }
  async delete(name) { return this.all.delete(name); }
}

// A device: its worker, its caches, and a server that is on some version and may fail for some paths.
function device() {
  const d = { caches: new FakeCaches(), server: 'v1', fail: () => false, hang: () => false, login: false, asked: [] };
  const fetchFn = async (r) => {
    const path = new URL(typeof r === 'string' ? r : r.url, `${ORIGIN}/`).pathname;
    d.asked.push(path);
    if (d.fail(path)) throw new TypeError('Failed to fetch');
    if (d.hang(path)) return new Promise(() => {});
    if (d.login) return new Response('<form>sign in</form>', { headers: { 'content-type': 'text/html' } });
    const main = path === '/' || path === '/index.html';
    return new Response(main ? `${d.server} <script type="module" src="app.js"></script>` : `${d.server} ${path}`, { headers: main || path === '/map.html' ? {} : { etag: `"${d.server}"` } }); // like the real server: no mark on HTML
  };
  class Req extends Request { constructor(u, i) { super(typeof u === 'string' ? new URL(u, `${ORIGIN}/`) : u, i); } }
  const boot = () => {
    const handlers = {};
    const self = { location: { href: `${ORIGIN}/sw.js`, origin: ORIGIN }, addEventListener: (t, f) => { handlers[t] = f; }, clients: { get: async () => ({ url: `${ORIGIN}/` }), claim: async () => {} }, skipWaiting: async () => {} };
    new Function('self', 'caches', 'fetch', 'URL', 'Request', 'setTimeout', read('sw.js'))(self, d.caches, fetchFn, URL, Req, (f) => setTimeout(f, 50));
    return handlers;
  };
  const life = async (type) => { let p; d.sw[type]({ waitUntil: (x) => { p = x; } }); await p; };
  d.start = async () => { d.sw = boot(); await life('install'); await life('activate'); };
  d.get = async (path, mode = 'no-cors') => {
    let p = null; const later = [];
    d.sw.fetch({ request: { method: 'GET', url: ORIGIN + path, mode, destination: mode === 'navigate' ? 'document' : '' }, clientId: 'c', resultingClientId: 'c', respondWith: (x) => { p = x; }, waitUntil: (x) => later.push(x) });
    const res = await (p || fetchFn(ORIGIN + path));
    const text = await res.text();
    await Promise.all(later);
    return text;
  };
  d.open = async () => (await d.get('/', 'navigate')).slice(0, 2);
  d.part = async (path) => { try { return (await d.get(path)).slice(0, 2); } catch { return 'failed'; } };
  return d;
}

test('a deploy shows up on the next load, whole', async () => {
  const d = device();
  await d.start();
  d.server = 'v2';
  assert.equal(await d.open(), 'v2');
  for (const f of ['/app.js', '/look.js', '/styles.css', '/look.css']) assert.equal(await d.part(f), 'v2');
});

for (const [what, lost] of [['the page', ['/', '/index.html']], ['app.js', ['/app.js']], ['a style', ['/look.css']], ['a module deep down', ['/protocol/upload.js']]]) {
  test(`a new version of which ${what} does not get through: the old one runs whole, now and offline`, async () => {
    const d = device();
    await d.start();
    d.server = 'v2';
    d.fail = (p) => lost.includes(p);
    assert.equal(await d.open(), 'v1');
    for (const f of ['/app.js', '/look.js', '/styles.css', '/look.css', '/protocol/upload.js']) assert.equal(await d.part(f), 'v1', f);
    d.fail = () => true;
    assert.equal(await d.open(), 'v1');
    for (const f of ['/app.js', '/look.js', '/look.css']) assert.equal(await d.part(f), 'v1', `${f} offline`);
    d.fail = () => false;
    assert.equal(await d.open(), 'v2', 'and the next good load brings the new one');
    assert.equal(await d.part('/app.js'), 'v2');
  });
}

test('a page that hangs half way does not hold the app up', async () => {
  const d = device();
  await d.start();
  d.server = 'v2';
  d.hang = (p) => p === '/map.html';
  assert.equal(await d.open(), 'v1');
  assert.equal(await d.part('/app.js'), 'v1');
});

test('no saved copy, after signing out and in, and a file that hangs: the page opens all the same', { timeout: 5000 }, async () => {
  const d = device();
  await d.start();
  for (const name of await d.caches.keys()) await d.caches.delete(name);
  d.hang = (p) => p === '/map.html';
  assert.equal(await d.open(), 'v1');
  assert.equal(await d.part('/app.js'), 'v1');
  d.hang = () => false;
  d.server = 'v2';
  assert.equal(await d.open(), 'v2');
  d.fail = () => true;
  assert.equal(await d.open(), 'v2', 'and offline works again after one good opening');
});

test('no room for the new version: the old one stays whole, and nothing half written is left', async () => {
  const d = device();
  await d.start();
  const before = (await d.caches.keys()).length;
  d.server = 'v2';
  d.caches.full = true;
  for (let i = 0; i < 3; i++) assert.equal(await d.open(), 'v1');
  assert.equal((await d.caches.keys()).length, before);
  assert.equal(await d.part('/app.js'), 'v1');
});

test('the same version again is not written again', async () => {
  const d = device();
  await d.start();
  d.caches.puts = 0;
  await d.open();
  assert.equal(d.caches.puts, 0);
});

test('signed out: the sign-in page is shown, and the saved app is not touched', async () => {
  const d = device();
  await d.start();
  d.login = true;
  assert.match(await d.get('/', 'navigate'), /sign in/);
  d.login = false;
  d.fail = () => true;
  assert.equal(await d.open(), 'v1');
});

test('pictures are kept once the page has asked for them, not before', async () => {
  const d = device();
  await d.start();
  assert.equal(d.asked.some((p) => p.startsWith('/look/')), false);
  assert.equal(await d.part('/look/meteor.jpg'), 'v1');
  d.server = 'v2';
  await d.open(); // a new version does not lose them
  d.fail = () => true;
  assert.notEqual(await d.part('/look/meteor.jpg'), 'failed');
});

/* ---------- a page and an app.js of two versions ---------- */

const IDS = (html) => new Set([...html.matchAll(/\bid="([^"]+)"/g)].map((m) => m[1]));

test('app.js asks the page for nothing the page before the themes did not have', () => {
  const before = JSON.parse(read('test/fixtures/page_before_themes.json'));
  const asked = new Set([...read('app.js').matchAll(/(?:\$|getElementById)\('([^']+)'\)/g)].map((m) => m[1]));
  assert.ok(asked.size > 40);
  for (const id of asked) assert.ok(before.ids.includes(id), `app.js needs #${id}, which an older saved page has not`);
  // And the other way round: the page still has everything the app.js before the themes asks for.
  const now = IDS(read('index.html'));
  for (const id of before.app) assert.ok(now.has(id), `the older app.js needs #${id}`);
});

test('app.js does not lean on look.js', () => {
  assert.doesNotMatch(read('app.js'), /scourgeLook|look\./);
});
