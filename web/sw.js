// App shell cache, so the page opens with no connection (the robot is often uploaded to away from Wi-Fi).
// Only the app's own files are kept, and only after a check that they are the app and not the sign-in page.
// Nothing from the server's API is ever cached here: builds, assets, the map, the session, partners,
// results and plans always go to the network (or to releases.js's own build storage). Signing out deletes
// this cache (net.js).
// The app is kept and served as one set: page, scripts and styles of one version, or none of them. Every opening of the
// page fetches the whole set, so a deploy shows up on the next load. If any file of it does not get through, the set
// from before runs, whole. A page of one version with a script of another can fail to start.
const CACHE_PREFIX = 'scourge-shell-';
const POINTER = CACHE_PREFIX + 'current'; // holds the name of the cache with the set in use
const LOOK_CACHE = 'scourge-look';
const PRACTICE = '/practice'; // the simulator: one private page of several megabytes, not part of the set
const PRACTICE_CACHE = 'scourge-practice';
const WAIT_MS = 10000; // how long the rest of a new set may take before the page opens without it
// Paths that carry session data or team data: never cached, never answered from the shell.
const NEVER = ['/builds', '/asset', '/map', '/session', '/login', '/logout', '/partners', '/partner/map', '/results', '/plans', '/manifest', '/download', '/install.ps1'];
const SHELL = [
  './',
  './index.html',
  './app.js',
  './styles.css',
  './app.css',
  './look.css',
  './look.js',
  './transport.js',
  './releases.js',
  './robots.js',
  './record.js',
  './recordui.js',
  './map.html',
  './mapdata.js',
  './mapstore.js',
  './maptab.js',
  './mapcloud.js',
  './net.js',
  './mapshare.js',
  './practice.js',
  './sheet.js',
  './practice.css',
  './partnerdata.js',
  './manifest.webmanifest',
  './protocol/index.js',
  './protocol/connection.js',
  './protocol/crc.js',
  './protocol/device.js',
  './protocol/errors.js',
  './protocol/framing.js',
  './protocol/md5.js',
  './protocol/program.js',
  './protocol/upload.js',
  './protocol/vendor/pako.mjs',
  './vendor/serial-polyfill.js',
  './icons/icon.svg',
  './icons/icon-192.png',
  './icons/icon-512.png',
];
// The robots' pictures and font. Not fetched ahead (a device with the themes off never needs them): kept once the page
// has asked for them. Without them the page is plainer and works the same.
const LOOK = [
  './look/archivo.woff2',
  './look/meteor.jpg',
  './look/chronos.jpg',
  './look/supernova.jpg',
  './look/meteor-ground.jpg',
  './look/chronos-ground.jpg',
  './look/supernova-ground.jpg',
];

// A page of the app, not the sign-in page the server sends to a visitor with no session.
async function looksLikeApp(url, res) {
  if (!res.ok || res.redirected) return false;
  if (!/\/(index\.html)?$/.test(new URL(url, self.location.href).pathname)) return true; // only the main page can be swapped for the sign-in page
  try { return /src="app\.js"/.test(await res.clone().text()); } catch { return false; }
}

// Fetches every file. Any failure (or the sign-in page) rejects: a set is complete or it is not a set.
async function fetchSet() {
  return Promise.all(SHELL.map(async (u) => {
    const res = await fetch(new Request(u, { cache: 'no-cache', credentials: 'same-origin' }));
    if (!(await looksLikeApp(u, res))) throw new Error(`${u} did not come back as the app (${res.status})`);
    return [u, res];
  }));
}

async function currentName() {
  const hit = await (await caches.open(POINTER)).match('./name');
  return hit ? hit.text() : null;
}

async function currentSet() {
  const name = await currentName();
  return name ? caches.open(name) : null;
}

// Writes the set beside the one in use and only then points to it, so a worker stopped half way changes nothing.
async function useSet(files) {
  const old = await currentName();
  const name = CACHE_PREFIX + Date.now().toString(36) + Math.random().toString(36).slice(2, 6);
  try {
    const cache = await caches.open(name);
    await Promise.all(files.map(([u, res]) => cache.put(u, res)));
    await (await caches.open(POINTER)).put('./name', new Response(name));
  } catch (e) {
    await caches.delete(name); // no room: leave nothing half written behind
    throw e;
  }
  if (old) await caches.delete(old);
}

// Whether the files are the ones in use already, going by the server's mark on each, or by the text where it sends none
// (it marks no HTML).
async function sameSet(files, set) {
  if (!set) return false;
  for (const [u, res] of files) {
    const [mark, had] = [res.headers.get('etag'), await set.match(u)];
    if (!had || had.headers.get('etag') !== mark) return false;
    if (!mark && (await had.text()) !== (await res.clone().text())) return false;
  }
  return true;
}

async function openPage(req) {
  const set = await currentSet();
  const saved = async () => (set ? (await set.match('./index.html')) || set.match('./') : null);
  let page;
  try { page = await fetch(req); } catch (e) {
    const old = await saved();
    if (old) return old;
    throw e;
  }
  if (!(await looksLikeApp('./', page))) return page; // the sign-in page, or the server's own error
  try {
    let timer;
    const late = new Promise((_, no) => { timer = setTimeout(() => no(new Error('too slow')), WAIT_MS); });
    const work = fetchSet();
    work.catch(() => {}); // may still fail after the wait is over
    const files = await Promise.race([work, late]);
    clearTimeout(timer);
    if (!(await sameSet(files, set))) await useSet(files);
    return (await (await currentSet()).match('./index.html')) || page;
  } catch { return (await saved()) || page; }
}

// The simulator: always asked for, and sent again only when it has changed. The copy is for offline and for a server in
// trouble. A session that has ended gets the server's refusal and loses the copy.
async function openPractice(event) {
  const cache = await caches.open(PRACTICE_CACHE);
  const had = await cache.match(PRACTICE);
  const mark = had && had.headers.get('etag');
  const stop = new AbortController();
  const timer = had ? setTimeout(() => stop.abort(), WAIT_MS) : null; // only the wait for an answer, not the download
  let res;
  try {
    res = await fetch(PRACTICE, { cache: 'no-store', credentials: 'same-origin', headers: mark ? { 'If-None-Match': mark } : {}, signal: stop.signal });
  } catch (e) {
    if (had) return had;
    throw e;
  } finally { clearTimeout(timer); }
  if (had && (res.status === 304 || res.status >= 500)) return had;
  if (res.status === 401 || res.status === 404) await caches.delete(PRACTICE_CACHE);
  else if (res.ok && !res.redirected) event.waitUntil(cache.put(PRACTICE, res.clone()).catch(() => {})); // no room: it needs the internet then
  return res;
}

self.addEventListener('install', (event) => {
  event.waitUntil((async () => {
    // All or nothing: if any file fails, install fails and the previous worker (with its complete set) keeps serving.
    await useSet(await fetchSet());
    await self.skipWaiting();
  })());
});

self.addEventListener('activate', (event) => {
  event.waitUntil((async () => {
    const name = await currentName();
    for (const key of await caches.keys()) {
      if (key.startsWith(CACHE_PREFIX) && key !== POINTER && key !== name) await caches.delete(key);
    }
    await self.clients.claim();
  })());
});

self.addEventListener('fetch', (event) => {
  const req = event.request;
  if (req.method !== 'GET') return;
  const url = new URL(req.url);
  if (url.origin !== self.location.origin) return;
  if (url.pathname === PRACTICE) { event.respondWith(openPractice(event)); return; }
  if (NEVER.some((p) => url.pathname === p || url.pathname.startsWith(p + '/'))) return;
  // The alliance partner page never uses this cache. It is not part of the offline app, and a
  // map.html cached from an older deploy may not have partner mode. Its map frame asks with
  // ?partner=1; its own files and the styles and modules it loads go to the network below.
  if (url.searchParams.get('partner') === '1' || /\/partner\.(html|js)$/.test(url.pathname)) return;
  event.respondWith((async () => {
    if (event.clientId) {
      const client = await self.clients.get(event.clientId);
      if (client && new URL(client.url).pathname.endsWith('/partner.html')) return fetch(req);
    }
    const path = url.pathname === '/' ? './' : '.' + url.pathname;
    if (req.mode === 'navigate' && (path === './' || path === './index.html')) return openPage(req);
    // The page's own files come from the set its page came from.
    if (SHELL.includes(path)) {
      const set = await currentSet();
      return (set && await set.match(path)) || fetch(req);
    }
    if (LOOK.includes(path)) {
      const pictures = await caches.open(LOOK_CACHE);
      try {
        const res = await fetch(req);
        if (res.ok && !res.redirected) await pictures.put(path, res.clone());
        return res;
      } catch (e) {
        const hit = await pictures.match(path);
        if (hit) return hit;
        throw e;
      }
    }
    try { return await fetch(req); } catch (e) {
      const set = req.mode === 'navigate' ? await currentSet() : null;
      const page = set && await set.match('./index.html');
      if (page) return page;
      throw e;
    }
  })());
});
