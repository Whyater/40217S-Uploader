// Sharing routes with alliance partners: the rules both the partner page and the Map tab's
// share panel use. No DOM and no storage, so Node can test it. Passwords only ever travel in a
// request header, never in a URL. Every call is a relative URL to the server that hosts the page.

export const PARTNER_PATH = '/partner.html';
// This file is loaded by the public partner page, which must not need any gated file, so the owner-side
// call below builds its own request options instead of importing net.js.
const CLIENT_HEADER = 'web-uploader web';
export const CODE_MIN = 8; // what the owner may set; the relay refuses less
const PARTNER_CODE_MIN = 4; // what a partner may type, so a password set before the rule still opens
export const CODE_MAX = 64;
export const NAME_MAX = 40;
// What a new team may see until the owner ticks more: the match autonomous from either starting tile.
export const DEFAULT_ROUTE_IDS = ['awp-L', 'awp-R'];
const ROUTE_ID = /^[A-Za-z0-9_.-]{1,40}$/;
const ROUTE_NAME_MAX = 60;
const ROUTES_MAX = 30;
const TIMEOUT_MS = 10000;
const RELEASE_TAG = /^build-\d{1,7}-[0-9a-f]{7,40}$/;

const isPlainObject = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);
const isNum = (v) => typeof v === 'number' && Number.isFinite(v);

/* ---------- names and passwords ---------- */

// The relay compares passwords trimmed and in lower case, so the page shows them that way too.
export function normalCode(raw) {
  return String(raw == null ? '' : raw).trim().toLowerCase();
}

// What the team name would make as a password: the guess an opponent tries first. Used only to warn, never as a suggestion.
const nameCode = (name) => String(name == null ? '' : name).toLowerCase().replace(/[^\x21-\x7e]/g, '').slice(0, CODE_MAX);

// 32 characters with nothing easy to misread (no l, o, 0 or 1), so a byte maps to one with no bias.
export const CODE_ALPHABET = 'abcdefghijkmnpqrstuvwxyz23456789';

// The suggested password for a new team: 12 random characters in groups of 4 joined by dashes
// ("k7mq-x3vt-9pah", 14 characters; the dashes are part of the code).
export function randomCode(getRandomValues = (a) => globalThis.crypto.getRandomValues(a), name = '') {
  for (;;) {
    const bytes = getRandomValues(new Uint8Array(12));
    const chars = Array.from(bytes, (b) => CODE_ALPHABET[b & 31]);
    const code = [chars.slice(0, 4), chars.slice(4, 8), chars.slice(8)].map((g) => g.join('')).join('-');
    if (code !== nameCode(name)) return code; // cannot happen with the dashes, but a suggestion never equals the name
  }
}

export function cleanName(raw) {
  return String(raw == null ? '' : raw).replace(/[\u0000-\u001f\u007f]/g, '').replace(/\s+/g, ' ').trim();
}

export function checkName(raw) {
  const value = cleanName(raw);
  if (!value) return { ok: false, value, message: 'Enter the team name.' };
  if ([...value].length > NAME_MAX) return { ok: false, value, message: `Keep the name to ${NAME_MAX} characters.` };
  return { ok: true, value, message: '' };
}

// For both sides: what a partner types, and what the owner sets.
export function checkCode(raw, { forPartner = false } = {}) {
  const value = normalCode(raw);
  if (!value) return { ok: false, value, message: forPartner ? 'Enter the password 40217S gave your team.' : 'Enter a password.' };
  if (value.length > CODE_MAX || !/^[\x20-\x7e]+$/.test(value)) {
    return { ok: false, value, message: 'Use plain letters, numbers and symbols only.' };
  }
  if (value.length < (forPartner ? PARTNER_CODE_MIN : CODE_MIN)) {
    return { ok: false, value, message: forPartner ? "That password didn't work. Ask the 40217S team to confirm it." : `Use at least ${CODE_MIN} characters.` };
  }
  return { ok: true, value, message: '' };
}

// A team name, a team number, or one short word can be guessed by anyone at the event.
// The owner may still choose one; the panel only says so.
export function isGuessable(code, name) {
  const c = normalCode(code);
  if (!c) return false;
  return c === nameCode(name) || c === normalCode(name) || /^\d{1,5}[a-z]{0,2}$/.test(c) || (/^[a-z]+$/.test(c) && c.length < 9);
}

/* ---------- what the owner copies ---------- */

// The link a partner opens: the team's own server, so it always matches where this page is.
export function partnerLink(origin) {
  return `${String(origin == null ? '' : origin).replace(/\/+$/, '')}${PARTNER_PATH}`;
}

export function shareMessage(code, link) {
  return `40217S Scourge match auton\n${link}\nPassword: ${code}`;
}

// "build-70-abc1234" -> "Build 70". "latest" -> "Newest build".
export function buildText(build) {
  if (build === 'latest') return 'Newest build';
  const m = /^build-(\d+)(?=-|$)/.exec(build || '');
  return m ? `Build ${m[1]}` : String(build || '');
}

export const isReleaseTag = (tag) => typeof tag === 'string' && RELEASE_TAG.test(tag);

export function dateText(iso, locale) {
  const ms = Date.parse(iso);
  if (!Number.isFinite(ms)) return '';
  return new Intl.DateTimeFormat(locale, { month: 'short', day: 'numeric' }).format(new Date(ms));
}

export function timeText(iso, locale) {
  const ms = typeof iso === 'number' ? iso : Date.parse(iso);
  if (!Number.isFinite(ms)) return '';
  return new Intl.DateTimeFormat(locale, { month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' }).format(new Date(ms));
}

/* ---------- talking to the server ---------- */

async function request(fetchFn, url, init, timeoutMs) {
  const ctl = typeof AbortController === 'undefined' ? null : new AbortController();
  const timer = setTimeout(() => { if (ctl) ctl.abort(); }, timeoutMs);
  try {
    const res = await fetchFn(url, { ...init, cache: 'no-store', signal: ctl ? ctl.signal : undefined });
    return { status: res.status, ok: res.ok, text: await res.text() };
  } finally {
    clearTimeout(timer);
  }
}

/* ---------- the partner's view ---------- */

// The route's own name; the plain "AWP" the robot calls the match autonomous means nothing to another team.
export function routeName(raw) {
  const name = String(raw == null ? '' : raw).replace(/[\u0000-\u001f\u007f]/g, '').replace(/\s+/g, ' ').trim().slice(0, ROUTE_NAME_MAX).trim();
  return !name || /^awp$/i.test(name) ? 'Match auton' : name;
}

// The server decides which routes a team may see, so the page keeps any route it is sent and only
// checks the shape: a safe id, and a drawable line.
function cleanRoute(r) {
  if (!isPlainObject(r) || typeof r.id !== 'string' || !ROUTE_ID.test(r.id) || !Array.isArray(r.samples)) return null;
  const samples = r.samples.filter((s) => isPlainObject(s) && isNum(s.t) && isNum(s.x) && isNum(s.y))
    .map((s) => ({ t: s.t, x: s.x, y: s.y, h: isNum(s.h) ? s.h : 0 }));
  if (samples.length < 2) return null;
  const events = (Array.isArray(r.events) ? r.events : []).filter((e) => isPlainObject(e) && isNum(e.t));
  const fromId = /-([LR])$/.exec(r.id);
  const side = r.side === 'L' || r.side === 'R' ? r.side : fromId ? fromId[1] : 'L';
  return { id: r.id, name: routeName(r.name), side, total_ms: isNum(r.total_ms) ? r.total_ms : null, samples, events };
}

// The picker's entries: a route and its mirror (awp-L, awp-R) are one choice, shown on the map with its own
// Left and Right switch. Any other route is its own choice. Each entry: { key, name, routes }.
export function groupRoutes(routes) {
  const groups = [];
  const byKey = new Map();
  for (const r of Array.isArray(routes) ? routes : []) {
    const key = r.id.replace(/-[LR]$/, '');
    let g = byKey.get(key);
    if (!g) { g = { key, name: r.name, routes: [] }; byKey.set(key, g); groups.push(g); }
    g.routes.push(r);
  }
  return groups;
}

// Keep only what the page shows, whatever arrived.
export function cleanPartnerData(body) {
  const b = isPlainObject(body) ? body : {};
  const seen = new Set();
  const routes = (Array.isArray(b.routes) ? b.routes : []).slice(0, ROUTES_MAX).map(cleanRoute).filter((r) => r && !seen.has(r.id) && seen.add(r.id));
  return {
    team: typeof b.team === 'string' ? b.team.slice(0, NAME_MAX) : '',
    tag: isReleaseTag(b.tag) ? b.tag : null,
    build: Number.isInteger(b.build) && b.build >= 0 ? b.build : null,
    generated: typeof b.generated === 'string' && Number.isFinite(Date.parse(b.generated)) ? b.generated : null,
    routes,
  };
}

// What the visualizer's load() takes: the prediction and nothing else.
export function partnerInput(data) {
  return {
    simulated: { schema: 1, tag: data.tag || '', build: data.build, generated: data.generated || '', routes: data.routes },
    mapData: null,
    csvTexts: [],
  };
}

// Ask the server for the routes shared with this password. Never throws for network trouble.
// status: ok | wrong (401) | busy (429) | server | network
export async function fetchPartnerMap({ code, fetchFn, timeoutMs = TIMEOUT_MS }) {
  let res;
  try {
    res = await request(fetchFn, '/partner/map', { headers: { 'X-Partner-Code': code }, credentials: 'same-origin' }, timeoutMs);
  } catch {
    return { status: 'network', data: null };
  }
  if (res.status === 401) return { status: 'wrong', data: null };
  if (res.status === 429) return { status: 'busy', data: null };
  let body = null;
  try { body = JSON.parse(res.text); } catch { /* a proxy page or an empty answer */ }
  if (!res.ok || !isPlainObject(body) || body.ok !== true) return { status: 'server', data: null };
  return { status: 'ok', data: cleanPartnerData(body) };
}

// What the page says about an answer. hadAccess: this device got in with the saved password before.
// cachedAt: when the copy still on screen was fetched, or null. cachedEmpty: that copy had no route.
// Returns { screen, kind, text }:
//   screen: lock | route | none   (none: signed in, but nothing is shared yet)
export function describePartner(result, { hadAccess = false, cachedAt = null, cachedEmpty = false, locale } = {}) {
  // When the relay can't answer, the saved copy stays: its route, or its "nothing yet".
  const kept = !cachedAt ? 'lock' : cachedEmpty ? 'none' : 'route';
  const at = cachedAt ? timeText(cachedAt, locale) : '';
  // Some locales end the time with "p.m.", which already closes the sentence.
  const saved = at ? ` Showing the copy from ${at}${at.endsWith('.') ? '' : '.'}` : '';
  switch (result.status) {
    case 'ok':
      return result.data.routes.length
        ? { screen: 'route', kind: '', text: '' }
        : { screen: 'none', kind: '', text: '' };
    case 'wrong':
      return hadAccess
        ? { screen: 'lock', kind: 'bad', text: '40217S has stopped sharing this route with this password. Ask them for a new one.' }
        : { screen: 'lock', kind: 'bad', text: "That password didn't work. Ask the 40217S team to confirm it." };
    case 'busy':
      return { screen: kept, kind: 'warn', text: `Too many tries. Wait a minute, then try again.${saved}` };
    case 'server':
      return { screen: kept, kind: 'warn', text: `Couldn't load the route. Try again in a minute.${saved}` };
    default:
      return { screen: kept, kind: 'warn', text: `Couldn't load the route. Check your connection and try again.${saved}` };
  }
}

/* ---------- the owner's list ---------- */

const cleanRouteIds = (list) => (Array.isArray(list) ? list : []).filter((id) => typeof id === 'string' && ROUTE_ID.test(id)).slice(0, ROUTES_MAX);

export function cleanTeams(list) {
  return (Array.isArray(list) ? list : []).filter((t) => isPlainObject(t) && typeof t.name === 'string' && typeof t.code === 'string')
    .map((t) => ({
      name: t.name, code: t.code, build: typeof t.build === 'string' ? t.build : 'latest', added: typeof t.added === 'string' ? t.added : '',
      routes: Array.isArray(t.routes) ? [...new Set(cleanRouteIds(t.routes))] : [...DEFAULT_ROUTE_IDS],
      // The server marks a stored password too short to work any more; only a new one fixes it.
      needsNewPassword: t.needs_new_password === true,
    }));
}

// What the owner may tick for a team: every route in the newest prediction, { id, name }.
export function cleanRouteChoices(list) {
  const seen = new Set();
  return (Array.isArray(list) ? list : [])
    .filter((c) => isPlainObject(c) && typeof c.id === 'string' && ROUTE_ID.test(c.id) && !seen.has(c.id) && seen.add(c.id))
    .map((c) => ({ id: c.id, name: typeof c.name === 'string' && c.name.trim() ? c.name.trim().slice(0, ROUTE_NAME_MAX) : c.id }));
}

// One call to /partners, signed in by the session cookie. Never throws for network trouble.
//   method GET (list), POST (add or update, body { name, code, build, routes }), DELETE (name)
// Returns { ok, status, teams, routeChoices, message, unauthorized }.
export async function partnersCall({ method = 'GET', body = null, name = '', fetchFn, timeoutMs = TIMEOUT_MS }) {
  const fail = (message, extra = {}) => ({ ok: false, status: 0, teams: null, routeChoices: [], message, unauthorized: false, ...extra });
  const headers = {};
  if (body) headers['Content-Type'] = 'application/json';
  if (method !== 'GET') headers['X-Scourge-Client'] = CLIENT_HEADER;
  const url = `/partners${method === 'DELETE' ? `?name=${encodeURIComponent(name)}` : ''}`;
  let res;
  try {
    res = await request(fetchFn, url, { method, headers, body: body ? JSON.stringify(body) : undefined, credentials: 'same-origin' }, timeoutMs);
  } catch {
    return fail("Couldn't reach the route service. Check the connection and try again.");
  }
  if (res.status === 401) return fail('You were signed out. Sign in again to continue.', { status: 401, unauthorized: true });
  let reply = null;
  try { reply = JSON.parse(res.text); } catch { /* not JSON */ }
  if (res.status === 429) return fail('Too many changes in a minute. Wait a moment, then try again.', { status: 429 });
  if (!res.ok || !isPlainObject(reply) || reply.ok !== true) {
    const error = isPlainObject(reply) && typeof reply.error === 'string' ? reply.error.slice(0, 160) : '';
    return fail(error ? sentence(error) : `The route service answered ${res.status}.`, { status: res.status });
  }
  return { ok: true, status: res.status, teams: cleanTeams(reply.teams), routeChoices: cleanRouteChoices(reply.route_choices), message: '', unauthorized: false };
}

// The relay's errors are short lower-case phrases; the panel shows them as sentences.
const sentence = (s) => s.charAt(0).toUpperCase() + s.slice(1) + (/[.!?]$/.test(s) ? '' : '.');
