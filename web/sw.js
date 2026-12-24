// App shell cache, so the page opens with no connection (the robot is often uploaded to away from Wi-Fi).
// Only the app's own files are kept, and only after a check that they are the app and not the sign-in page.
// Nothing from the server's API is ever cached here: builds, assets, the map, the session, partners,
// results and plans always go to the network (or to releases.js's own build storage). Signing out deletes
// this cache (net.js). Files come network first, so a deploy shows up on the next load whatever VERSION says.
const VERSION = 'dev';
const CACHE_PREFIX = 'scourge-shell-';
const CACHE = CACHE_PREFIX + VERSION;
// Paths that carry session data or team data: never cached, never answered from the shell.
const NEVER = ['/builds', '/asset', '/map', '/session', '/login', '/logout', '/partners', '/partner/map', '/results', '/plans', '/manifest', '/download', '/install.ps1'];
const SHELL = [
  './',
  './index.html',
  './app.js',
  './styles.css',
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
  './look/fireball.jpg',
  './look/meteor-ground.jpg',
  './look/chronos-ground.jpg',
  './look/fireball-ground.jpg',
];

// A page of the app, not the sign-in page the server sends to a visitor with no session.
async function looksLikeApp(url, res) {
  if (!res.ok || res.redirected) return false;
  if (!/\/(index\.html)?$/.test(new URL(url, self.location.href).pathname)) return true; // only the main page can be swapped for the sign-in page
  try { return /src="app\.js"/.test(await res.clone().text()); } catch { return false; }
}

self.addEventListener('install', (event) => {
  event.waitUntil((async () => {
    const cache = await caches.open(CACHE);
    // All or nothing: if any file fails (or comes back as the sign-in page), install fails and the
    // previous worker (with its complete cache) keeps serving.
    const files = await Promise.all(SHELL.map(async (u) => {
      const res = await fetch(new Request(u, { cache: 'reload', credentials: 'same-origin' }));
      if (!(await looksLikeApp(u, res))) throw new Error(`${u} did not come back as the app (${res.status})`);
      return [u, res];
    }));
    await Promise.all(files.map(([u, res]) => cache.put(u, res)));
    await self.skipWaiting();
  })());
});

self.addEventListener('activate', (event) => {
  event.waitUntil((async () => {
    for (const key of await caches.keys()) {
      if (key.startsWith(CACHE_PREFIX) && key !== CACHE) await caches.delete(key);
    }
    await self.clients.claim();
  })());
});

self.addEventListener('fetch', (event) => {
  const req = event.request;
  if (req.method !== 'GET') return;
  const url = new URL(req.url);
  if (url.origin !== self.location.origin) return;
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
    const shell = await caches.open(CACHE);
    try {
      const res = await fetch(req);
      // Keep a fresh copy of the app's own files for the next time there is no connection.
      const path = url.pathname === '/' ? './' : '.' + url.pathname;
      if ((SHELL.includes(path) || LOOK.includes(path)) && await looksLikeApp(req.url, res)) await shell.put(path, res.clone());
      return res;
    } catch (e) {
      const hit = await shell.match(req, { ignoreSearch: true });
      if (hit) return hit;
      if (req.mode === 'navigate') {
        const page = await shell.match('./index.html') || await shell.match('./');
        if (page) return page;
      }
      throw e;
    }
  })());
});
