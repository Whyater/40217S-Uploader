// How the web app talks to the team's server. The app is hosted by the same Worker that answers
// /builds, /asset, /map and the rest, so every call is a relative URL with the session cookie.
// No team code is ever held by a page: signing in happens on /login and the cookie does the rest.
// No DOM work here beyond the one navigation, so Node can test it.

export const CLIENT_VERSION = 'web';
export const CLIENT_HEADER = `web-uploader ${CLIENT_VERSION}`;
export const SIGNED_OUT = 'You were signed out. Sign in again to continue.';

// Every Cache Storage cache and IndexedDB database the app keeps starts with this.
const OWN = 'scourge';

// The options every call to the server carries: the session cookie (same origin only), and on a
// request that changes something, the header the server requires of cookie-only callers.
export function apiInit(init = {}) {
  const method = String(init.method || 'GET').toUpperCase();
  const headers = { ...(init.headers || {}) };
  if (method !== 'GET' && method !== 'HEAD' && !headers['X-Scourge-Client']) headers['X-Scourge-Client'] = CLIENT_HEADER;
  return { ...init, headers, credentials: 'same-origin' };
}

export function loginUrl(loc) {
  // One leading slash only, so a page address can never turn into a link to another site.
  const path = loc && typeof loc.pathname === 'string' && loc.pathname.startsWith('/') ? loc.pathname.replace(/^\/{2,}/, '/') : '/';
  const search = loc && typeof loc.search === 'string' ? loc.search : '';
  return `/login?next=${encodeURIComponent(path + search)}`;
}

let handler = null;
// Tests replace the navigation; the page leaves it alone.
export function setLoginHandler(fn) { handler = typeof fn === 'function' ? fn : null; }

// A 401 from any call: the session ended, so go and sign in (a full navigation), and come back here after.
export function goToLogin() {
  const loc = typeof location === 'undefined' ? null : location;
  if (handler) { handler(loginUrl(loc)); return; }
  if (!loc) return;
  try { loc.assign(loginUrl(loc)); } catch { /* the page is going away anyway */ }
}

// Signing out makes this device forget everything the app stored: every scourge-* cache (the app shell,
// downloaded builds, lists) and every IndexedDB database (route files, the map download).
function dropDatabase(idb, name) {
  return new Promise((resolve) => {
    try {
      const req = idb.deleteDatabase(name);
      // A connection this page still holds blocks the delete until the page leaves; that is fine, it finishes then.
      req.onsuccess = req.onerror = req.onblocked = () => resolve();
    } catch { resolve(); }
  });
}

async function clearLocalCopies() {
  try {
    if (typeof caches !== 'undefined') {
      for (const key of await caches.keys()) if (key.startsWith(OWN)) await caches.delete(key);
    }
  } catch { /* nothing to clear */ }
  try {
    const { clearCloud } = await import('./mapstore.js');
    await clearCloud();
  } catch { /* nothing saved */ }
  try {
    if (typeof indexedDB !== 'undefined') {
      const names = new Set(['scourge-map']);
      if (typeof indexedDB.databases === 'function') {
        try { for (const d of await indexedDB.databases()) if (d && typeof d.name === 'string' && d.name.startsWith(OWN)) names.add(d.name); } catch { /* use the known name */ }
      }
      for (const name of names) await dropDatabase(indexedDB, name);
    }
  } catch { /* nothing to clear */ }
}

// POST /logout, clear what this device kept, then go to the sign-in page.
// Returns { ok } and goes nowhere when the server could not be reached, so the person is
// never shown a signed-out page while the cookie is still valid.
export async function signOut({ fetchFn = (u, i) => fetch(u, i) } = {}) {
  try {
    const res = await fetchFn('/logout', apiInit({ method: 'POST', cache: 'no-store' }));
    if (res.status !== 204 && res.status !== 200 && res.status !== 401) return { ok: false };
  } catch {
    return { ok: false };
  }
  await clearLocalCopies();
  if (handler) handler('/login'); else if (typeof location !== 'undefined') { try { location.assign('/login'); } catch { /* leaving */ } }
  return { ok: true };
}
