// The Practice tab: what it says when the simulator can't be shown, the copy kept for offline (sw.js), and that the
// simulator itself, which is private, is nowhere in this public repository or in a file a partner can load.
// The server's side of it (who gets the page) is tested in relay/test/lockdown.test.js.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync, readFileSync, statSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { join } from 'node:path';
import { problems } from '../../relay/practice.mjs';
import { askServer, noteFor, SAVED_IN } from '../practice.js';

const ROOT = fileURLToPath(new URL('..', import.meta.url));
const REPO = fileURLToPath(new URL('../..', import.meta.url));
const read = (n) => readFileSync(join(ROOT, n), 'utf8');
const ORIGIN = 'https://x.example';

/* ---------- it stays private ---------- */

test('no file of this repository is the simulator, or big enough to be', () => {
  const list = spawnSync('git', ['ls-files', '-co', '--exclude-standard', '-z'], { cwd: REPO, encoding: 'utf8' });
  assert.equal(list.status, 0, list.stderr);
  const files = list.stdout.split('\0').filter((f) => f && existsSync(join(REPO, f)));
  assert.ok(files.length > 60, 'the scan found the repository');
  for (const f of files) {
    if (/\.html$/.test(f)) assert.ok(['web/index.html', 'web/map.html', 'web/partner.html'].includes(f), `${f}: a page that is not one of the app's three`);
    if (!f.startsWith('ScourgeUploader')) assert.ok(statSync(join(REPO, f)).size < 400_000, `${f} is over 400 KB`);
    if (!/\.(png|jpg|woff2)$/.test(f) && f !== 'web/test/practice.test.mjs') {
      // What a page with a compiled program in it can't do without.
      assert.doesNotMatch(readFileSync(join(REPO, f), 'utf8'), /WebAssembly\.(instantiate|compile|Module)|AGFzbQ/, `${f} holds a compiled program`);
    }
  }
});

test('what a partner can load without the password says nothing of the tab', () => {
  const open = /const PUBLIC_FILES = new Set\(\[([\s\S]*?)\]\)/.exec(readFileSync(join(REPO, 'relay/src/index.js'), 'utf8'))[1];
  const files = [...open.matchAll(/"\/([^"]+)"/g)].map((m) => m[1]);
  assert.ok(files.includes('partner.html') && files.length >= 6, files.join());
  for (const f of files) assert.doesNotMatch(read(f), /practice|simulator tab/i, f);
});

const GOOD = `<!doctype html><svg xmlns="http://www.w3.org/2000/svg"></svg><script>const s = '<img src="x.png">';${'/* */'.repeat(3000)}</script></html>`;

test('the publish command looks at the file first: one whole page that loads nothing', () => {
  assert.deepEqual(problems(Buffer.from(GOOD)), []);
  for (const [why, text] of [
    [/not a web page/, GOOD.slice(20)], [/cut off/, GOOD.slice(0, -10)], [/only \d+ bytes/, '<!doctype html><script></script></html>'],
    [/outside address: evil\.example/, GOOD.replace('</html>', '<a href="https://evil.example/x"></a></html>')],
    [/outside address: evil\.example/, GOOD.replace('const s', "new WebSocket('wss://evil.example'); const s")],
    [/loads another file: app\.js/, GOOD.replace('</html>', '<script src="app.js"></script></html>')],
    [/loads another file: \/x\.png/, GOOD.replace('</html>', '<img alt="" src=/x.png></html>')],
    [/key or a token/, GOOD.replace('const s', `const t = 'ghp_${'a'.repeat(36)}', s`)],
    [/is the most/, GOOD.replace('</script>', `/*${'x'.repeat(20_000_000)}*/</script>`)],
  ]) assert.match(problems(Buffer.from(text)).join(), why);
});

test('the publish command refuses a file inside this repository, and says how it is used', () => {
  const run = (...args) => spawnSync(process.execPath, [join(REPO, 'relay/practice.mjs'), ...args], { encoding: 'utf8', env: { ...process.env, PRACTICE_KEY: '/nowhere', PRACTICE_SITE: 'http://127.0.0.1:9' } });
  for (const args of [[], ['publish'], ['publish', '/nowhere.html'], ['what']]) assert.match(run(...args).stderr, /^usage:/);
  const inside = run('publish', join(ROOT, 'index.html'));
  assert.deepEqual([inside.status, /outside this repository/.test(inside.stderr)], [1, true]);
  assert.match(run('status').stderr, /key file is not on this computer/);
});

test('the private half of the key is nowhere in this repository', () => {
  const found = spawnSync('git', ['grep', '-lE', 'BEGIN [A-Z ]*PRIVATE KEY-----'], { cwd: REPO, encoding: 'utf8' });
  assert.equal(found.stdout, '');
});

/* ---------- what the tab says ---------- */

const answer = (status, headers = {}) => async (url, init) => {
  assert.deepEqual([url, init.method, init.credentials], ['/practice', 'HEAD', 'same-origin']);
  return new Response(null, { status, headers });
};
const gone = async () => { throw new TypeError('Failed to fetch'); };
const nothing = async () => null;
const copy = async () => new Response('x', { headers: { 'Last-Modified': 'Wed, 23 Dec 2026 20:00:00 GMT' } });
const DATE = 'Thu, 24 Dec 2026 20:00:00 GMT';

test('each answer of the server has its own state', async () => {
  assert.deepEqual(await askServer({ fetchFn: answer(200, { 'Last-Modified': DATE }), saved: copy }), { state: 'open', updated: DATE });
  assert.deepEqual(await askServer({ fetchFn: answer(401), saved: copy }), { state: 'signin' }, 'a copy never stands in for a session that ended');
  assert.deepEqual(await askServer({ fetchFn: answer(404), saved: copy }), { state: 'none' });
  assert.deepEqual(await askServer({ fetchFn: answer(500), saved: nothing }), { state: 'error' });
  assert.deepEqual(await askServer({ fetchFn: gone, saved: nothing }), { state: 'offline' });
  for (const fetchFn of [gone, answer(500)]) assert.equal((await askServer({ fetchFn, saved: copy })).updated, 'Wed, 23 Dec 2026 20:00:00 GMT');
});

test('a server that never answers counts as no connection', async () => {
  const hang = (u, init) => new Promise((_, no) => { init.signal.addEventListener('abort', () => no(new Error('aborted'))); });
  assert.deepEqual(await askServer({ fetchFn: hang, saved: nothing, waitMs: 20 }), { state: 'offline' });
});

test('the line says which simulator it is, and every trouble has its own words', () => {
  assert.equal(noteFor('open', DATE), 'Simulator from Dec 24, 2026. Your runs are saved in this browser only.');
  assert.equal(noteFor('open'), 'Your runs are saved in this browser only.');
  const states = ['loading', 'open', 'busy', 'none', 'offline', 'error'];
  assert.equal(new Set(states.map((s) => noteFor(s))).size, states.length);
});

/* ---------- the copy for offline ---------- */

// sw.js with one saved page and a server whose answer each test sets.
function worker({ saved = null } = {}) {
  const store = new Map(saved ? [['/practice', saved]] : []);
  const w = { store, asked: [], server: gone };
  const handlers = {};
  const cache = {
    match: async (k) => { const hit = store.get(k); return hit && new Response(hit.body, { headers: hit.headers }); },
    put: async (k, res) => { store.set(k, { body: await res.text(), headers: Object.fromEntries(res.headers) }); },
  };
  const caches = { open: async (name) => { assert.equal(name, SAVED_IN); return cache; }, delete: async (name) => { assert.equal(name, SAVED_IN); store.clear(); } };
  const self = { location: { href: `${ORIGIN}/sw.js`, origin: ORIGIN }, addEventListener: (t, f) => { handlers[t] = f; } };
  const fetchFn = async (url, init) => { w.asked.push({ url, headers: init.headers }); return w.server(url, init); };
  new Function('self', 'caches', 'fetch', 'setTimeout', read('sw.js'))(self, caches, fetchFn, (f) => setTimeout(f, 30));
  w.open = async (method = 'GET') => {
    let p = null; const later = [];
    handlers.fetch({ request: { method, url: `${ORIGIN}/practice`, mode: 'navigate' }, respondWith: (x) => { p = x; }, waitUntil: (x) => later.push(x) });
    if (!p) return null;
    const res = await p;
    await Promise.all(later);
    return res;
  };
  return w;
}
const OLD = { body: 'v1', headers: { etag: '"v1"', 'content-security-policy': "default-src 'none'" } };

test('the first opening keeps a copy, rules and all, and the next one works with no connection', async () => {
  const w = worker();
  w.server = async () => new Response('v1', { headers: OLD.headers });
  assert.equal(await (await w.open()).text(), 'v1');
  w.server = gone;
  const res = await w.open();
  assert.equal(await res.text(), 'v1');
  assert.equal(res.headers.get('content-security-policy'), "default-src 'none'");
});

test('unchanged is not downloaded again, a new one replaces the copy', async () => {
  const w = worker({ saved: OLD });
  w.server = async () => new Response(null, { status: 304 });
  assert.equal(await (await w.open()).text(), 'v1');
  assert.equal(w.asked[0].headers['If-None-Match'], '"v1"');
  w.server = async () => new Response('v2', { headers: { etag: '"v2"' } });
  assert.equal(await (await w.open()).text(), 'v2');
  assert.equal(w.store.get('/practice').body, 'v2');
});

test('a session that ended gets the refusal and loses the copy', async () => {
  const w = worker({ saved: OLD });
  w.server = async () => new Response('{}', { status: 401 });
  assert.equal((await w.open()).status, 401);
  assert.equal(w.store.size, 0);
  w.server = gone;
  await assert.rejects(w.open());
});

test('a server in trouble, or one that hangs, leaves the copy usable', async () => {
  const w = worker({ saved: OLD });
  w.server = async () => new Response('{}', { status: 500 });
  assert.equal(await (await w.open()).text(), 'v1');
  w.server = (u, init) => new Promise((_, no) => { init.signal.addEventListener('abort', () => no(new Error('aborted'))); });
  assert.equal(await (await w.open()).text(), 'v1');
});

test('only opening the page goes through this, and signing out deletes the copy with the rest', async () => {
  assert.equal(await worker({ saved: OLD }).open('HEAD'), null);
  assert.ok(SAVED_IN.startsWith('scourge'), 'net.js deletes every cache with this start at sign-out');
});
