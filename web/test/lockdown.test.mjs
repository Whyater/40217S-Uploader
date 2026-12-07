// The web app is hosted by the team's server behind a password. These checks keep it that way: no
// address outside that server in the code, every call carrying the session, and a clean sign-out.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync, readFileSync, statSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { join } from 'node:path';
import { apiInit, loginUrl, goToLogin, setLoginHandler, signOut, CLIENT_HEADER } from '../net.js';

const ROOT = fileURLToPath(new URL('..', import.meta.url));

// Every text file of the app, leaving out tests and vendored libraries.
function appFiles(dir = ROOT, out = []) {
  for (const name of readdirSync(dir)) {
    if (name === 'test' || name === 'vendor' || name === 'node_modules') continue;
    const path = join(dir, name);
    if (statSync(path).isDirectory()) appFiles(path, out);
    else if (/\.(js|mjs|html|css|webmanifest|json)$/.test(name)) out.push(path);
  }
  return out;
}

test('no source file reaches GitHub, raw.githubusercontent, the old Pages build folder or the old Pages address', () => {
  const files = appFiles();
  assert.ok(files.length > 15, 'the scan found the app');
  for (const f of files) {
    const text = readFileSync(f, 'utf8');
    for (const banned of ['raw.githubusercontent', 'api.github.com', 'github.com/Whyater/40217S-Uploader/releases', './build/', 'whyater.github.io']) {
      assert.equal(text.includes(banned), false, `${f.replace(ROOT, 'web/')} mentions ${banned}`);
    }
  }
});

test('no source file sends a team code from the page', () => {
  for (const f of appFiles()) {
    assert.equal(/X-Team-Code/i.test(readFileSync(f, 'utf8')), false, `${f.replace(ROOT, 'web/')} sets X-Team-Code`);
  }
});

test('apiInit: the cookie on every call, the client header on every call that changes something', () => {
  const get = apiInit({ cache: 'no-store' });
  assert.equal(get.credentials, 'same-origin');
  assert.equal('X-Scourge-Client' in get.headers, false);
  assert.equal(get.cache, 'no-store');
  for (const method of ['POST', 'PUT', 'DELETE', 'post']) {
    const init = apiInit({ method, headers: { 'Content-Type': 'application/json' } });
    assert.equal(init.credentials, 'same-origin');
    assert.equal(init.headers['X-Scourge-Client'], CLIENT_HEADER);
    assert.match(CLIENT_HEADER, /^web-uploader \S+$/);
    assert.equal(init.headers['Content-Type'], 'application/json');
  }
  assert.equal(apiInit({ method: 'POST', headers: { 'X-Scourge-Client': 'web-uploader 9' } }).headers['X-Scourge-Client'], 'web-uploader 9');
});

test('a 401 goes to /login with the page to come back to', () => {
  assert.equal(loginUrl({ pathname: '/', search: '' }), '/login?next=%2F');
  assert.equal(loginUrl({ pathname: '/index.html', search: '?tab=map' }), '/login?next=%2Findex.html%3Ftab%3Dmap');
  assert.equal(loginUrl({ pathname: '//evil.example', search: '' }), '/login?next=%2Fevil.example');
  assert.equal(loginUrl(null), '/login?next=%2F');
  const seen = [];
  setLoginHandler((u) => seen.push(u));
  try {
    globalThis.location = { pathname: '/partner-admin', search: '' };
    goToLogin();
    assert.deepEqual(seen, ['/login?next=%2Fpartner-admin']);
  } finally {
    setLoginHandler(null);
    delete globalThis.location;
  }
});

test('Sign out posts /logout, makes the device forget every cache and database, then goes to /login', async () => {
  const deleted = [];
  globalThis.caches = {
    async keys() { return ['scourge-shell-abc', 'scourge-bt-build-1-aaaaaaa', 'scourge-meta', 'scourge-build-a', 'other-site']; },
    async delete(k) { deleted.push(k); return true; },
  };
  const dbs = [];
  globalThis.indexedDB = {
    async databases() { return [{ name: 'scourge-map' }, { name: 'scourge-extra' }, { name: 'not-ours' }]; },
    deleteDatabase(name) { dbs.push(name); const req = {}; setTimeout(() => req.onsuccess && req.onsuccess(), 0); return req; },
  };
  const calls = [];
  const seen = [];
  setLoginHandler((u) => seen.push(u));
  try {
    const r = await signOut({ fetchFn: async (url, init) => { calls.push([url, init]); return new Response(null, { status: 204 }); } });
    assert.deepEqual(r, { ok: true });
    assert.equal(calls[0][0], '/logout');
    assert.equal(calls[0][1].method, 'POST');
    assert.equal(calls[0][1].credentials, 'same-origin');
    assert.equal(calls[0][1].headers['X-Scourge-Client'], CLIENT_HEADER);
    assert.deepEqual(deleted, ['scourge-shell-abc', 'scourge-bt-build-1-aaaaaaa', 'scourge-meta', 'scourge-build-a'], 'every scourge-* cache goes, nothing else');
    assert.deepEqual(dbs.sort(), ['scourge-extra', 'scourge-map'], 'every scourge-* database goes');
    assert.deepEqual(seen, ['/login']);

    // Server out of reach: nothing is cleared and the page stays, so nobody thinks they are signed out.
    deleted.length = 0; seen.length = 0;
    const bad = await signOut({ fetchFn: async () => { throw new TypeError('Failed to fetch'); } });
    assert.deepEqual(bad, { ok: false });
    assert.deepEqual(deleted, []);
    assert.deepEqual(seen, []);
  } finally {
    setLoginHandler(null);
    delete globalThis.caches;
    delete globalThis.indexedDB;
  }
});

test('the page has one Sign Out control, and no team code box', () => {
  const html = readFileSync(join(ROOT, 'index.html'), 'utf8');
  assert.equal((html.match(/id="sign-out"/g) || []).length, 1);
  assert.doesNotMatch(html, /map-code|Team code|team code/);
});

test('sw.js never caches or answers the API paths', () => {
  const src = readFileSync(join(ROOT, 'sw.js'), 'utf8');
  const listed = JSON.parse(/const NEVER = (\[[^\]]*\]);/.exec(src)[1].replace(/'/g, '"'));
  // Run its fetch handler for each path: it must not take the request (no respondWith).
  const handlers = {};
  const sandbox = new Function('self', 'caches', 'fetch', 'URL', 'Request', `${src}; return true;`);
  const selfStub = { location: { href: 'https://x.example/sw.js', origin: 'https://x.example' }, addEventListener: (type, fn) => { handlers[type] = fn; }, clients: {}, skipWaiting() {} };
  sandbox(selfStub, {}, async () => { throw new Error('network'); }, URL, Request);
  for (const p of ['/builds', '/asset', '/map', '/session', '/login', '/logout', '/partners', '/partner/map', '/results', '/plans', '/manifest', '/download', '/install.ps1']) {
    assert.ok(listed.includes(p), `${p} is on the list`);
    let took = false;
    handlers.fetch({ request: { method: 'GET', url: `https://x.example${p}?tag=a`, mode: 'cors' }, respondWith() { took = true; } });
    assert.equal(took, false, `${p} goes straight to the network`);
  }
  let took = false;
  handlers.fetch({ request: { method: 'POST', url: 'https://x.example/app.js', mode: 'cors' }, respondWith() { took = true; } });
  assert.equal(took, false, 'only GETs are ever answered');
});

test('the public partner pages load only public files, and map.html loads and fetches nothing', () => {
  const PUBLIC = new Set(['partner.html', 'partner.js', 'partnerdata.js', 'mapdata.js', 'map.html', 'styles.css', 'manifest.webmanifest']);
  const read = (n) => readFileSync(join(ROOT, n), 'utf8');
  const seen = new Set(['partner.html']);
  const walk = (name) => {
    for (const m of read(name).matchAll(/^import[^'"]*['"]\.\/([^'"]+)['"]/gm)) {
      assert.ok(PUBLIC.has(m[1]), `${name} imports ${m[1]}, which is not public`);
      if (!seen.has(m[1])) { seen.add(m[1]); walk(m[1]); }
    }
  };
  for (const m of read('partner.html').matchAll(/(?:src|href)="([^"#]+)"/g)) {
    if (m[1].startsWith('icons/')) continue;
    assert.ok(PUBLIC.has(m[1]), `partner.html loads ${m[1]}, which is not public`);
    seen.add(m[1]);
    if (m[1].endsWith('.js')) walk(m[1]);
  }
  assert.ok(seen.has('partner.js') && seen.has('partnerdata.js') && seen.has('mapdata.js'));
  const map = read('map.html');
  assert.equal(/^\s*import\b[^\n]*from/m.test(map), false, 'map.html imports nothing');
  assert.equal(/<script[^>]*\ssrc=/.test(map), false, 'map.html loads no script file');
  assert.equal(/\b(fetch|XMLHttpRequest|WebSocket)\b/.test(map), false, 'map.html makes no requests');
});
