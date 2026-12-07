// The Route Map download: the request, and what to show when it fails. No DOM and no globals,
// so Node can test it. The page is hosted by the same server, so every call is a relative URL that
// carries the session cookie. A page never holds a team code.
import { apiInit } from './net.js';

const TIMEOUT_MS = 10000;
const SEND_TIMEOUT_MS = 20000; // the server waits on GitHub, and a drawing can be a long upload on a phone

const isPlainObject = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);

export function mapUrl(tag) {
  return `/map${tag ? `?build=${encodeURIComponent(tag)}` : ''}`;
}

// Keep only what the page uses, whatever the server (or a damaged cache) sent.
export function cleanResponse(body) {
  const b = isPlainObject(body) ? body : {};
  const stamp = b.recorded_updated;
  return {
    sim: isPlainObject(b.sim) ? b.sim : null,
    recorded: isPlainObject(b.recorded) ? b.recorded : null,
    recorded_updated: typeof stamp === 'string' || typeof stamp === 'number' ? stamp : null,
    sim_is_latest: b.sim_is_latest === true,
  };
}

// One request with a time limit that covers reading the body too.
async function request(fetchFn, url, init, timeoutMs, readErrors = false) {
  const ctl = typeof AbortController === 'undefined' ? null : new AbortController();
  const timer = setTimeout(() => { if (ctl) ctl.abort(); }, timeoutMs);
  try {
    const res = await fetchFn(url, { ...init, signal: ctl ? ctl.signal : undefined });
    const text = !readErrors && (res.status === 401 || !res.ok) ? '' : await res.text();
    return { status: res.status, ok: res.ok, text };
  } finally {
    clearTimeout(timer);
  }
}

// Download the map and keep it. Never throws for network trouble.
//   store: loadCloud / saveCloud / clearCloud (mapstore.js)
//   tag:   the build downloaded on this device, or null
// Returns { status, reason, response, fetched }:
//   fresh          just downloaded
//   offline        download failed; response is the last good one
//   offline-empty  download failed and there is nothing stored
//   unauthorized   the server says the session ended; the saved data was cleared
// reason is 'network' or 'server' when the download failed.
export async function syncCloud({ store, fetchFn, tag = null, now = Date.now, timeoutMs = TIMEOUT_MS }) {
  let rec = null;
  try { rec = await store.loadCloud(); } catch { /* unreadable storage: nothing is shown from it */ }
  const cached = rec && rec.response ? cleanResponse(rec.response) : null;
  const failed = (reason) => (cached
    ? { status: 'offline', reason, response: cached, fetched: rec.fetched || null }
    : { status: 'offline-empty', reason, response: null, fetched: null });

  let res;
  try {
    res = await request(fetchFn, mapUrl(tag), apiInit({ cache: 'no-store' }), timeoutMs);
  } catch {
    return failed('network');
  }
  if (res.status === 401) {
    try { await store.clearCloud(); } catch { /* the answer is still no */ }
    return { status: 'unauthorized', reason: null, response: null, fetched: null };
  }
  if (!res.ok) return failed('server');

  let body;
  try { body = JSON.parse(res.text); } catch { return failed('server'); }
  if (!isPlainObject(body) || body.ok !== true) return failed('server');

  const response = cleanResponse(body);
  const fetched = now();
  // If the phone can't save it, the map still shows this download for now.
  try { await store.saveCloud({ tag: tag || null, fetched, response }); } catch { /* not saved */ }
  return { status: 'fresh', reason: null, response, fetched };
}

/* ---------- proposed auto plans ---------- */

const PLAN_SENT = 'Sent as a proposed plan. No robot code changed.';
const PLAN_SIGNED_OUT = 'You were signed out. Sign in again, then send the plan again.';
const PLAN_OFFLINE = "Couldn't reach the internet. Your drawing is still here, send it when you're online.";

// Only our own origin and our own frame count. Returns { id, plan } or null.
export function acceptPlanSend(event, frameWindow, origin) {
  if (!event || !frameWindow || event.origin !== origin || event.source !== frameWindow) return null;
  const d = event.data;
  if (!isPlainObject(d) || d.type !== 'scourge-plan-send' || !isPlainObject(d.plan)) return null;
  if (typeof d.id !== 'string' && !Number.isFinite(d.id)) return null;
  return { id: d.id, plan: d.plan };
}

// Send a drawn plan to the server. Never throws for network trouble.
// Returns { ok, message, unauthorized }. message is the text the page shows.
// On unauthorized the caller sends the person to sign in again, the same as a 401 on the map.
export async function sendPlan({ plan, fetchFn, timeoutMs = SEND_TIMEOUT_MS }) {
  const answer = (ok, message, unauthorized = false) => ({ ok, message, unauthorized });
  const failed = (detail) => answer(false, `The plan didn't send (${detail}). Your drawing is still here.`);

  let body;
  try { body = JSON.stringify(plan); } catch { return failed("the drawing couldn't be read"); }

  let res;
  try {
    res = await request(fetchFn, '/plans', apiInit({
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body,
      cache: 'no-store',
    }), timeoutMs, true);
  } catch {
    return answer(false, PLAN_OFFLINE);
  }
  if (res.status === 401) return answer(false, PLAN_SIGNED_OUT, true);

  let reply = null;
  try { reply = JSON.parse(res.text); } catch { /* a proxy page, or an empty answer */ }
  if (!res.ok) {
    const error = isPlainObject(reply) && typeof reply.error === 'string' ? reply.error.slice(0, 200) : '';
    return failed(error || `the server answered ${res.status}`);
  }
  if (!isPlainObject(reply) || reply.ok !== true) return failed('the server gave an unexpected answer');
  return answer(true, PLAN_SENT);
}

// Tell the page how a send went: its API if that can be reached, otherwise a message.
export function replyToPlanPage(frameWindow, origin, { id, ok, message }) {
  if (!frameWindow) return;
  try {
    const api = frameWindow.ScourgeMap;
    if (api && typeof api.planResult === 'function') { api.planResult({ id, ok, message }); return; }
  } catch { /* try the message below */ }
  try { frameWindow.postMessage({ type: 'scourge-plan-result', id, ok, message }, origin); } catch { /* the frame is gone */ }
}

/* ---------- words ---------- */

export function whenText(ms, locale) {
  if (!Number.isFinite(ms)) return 'an earlier visit';
  return new Intl.DateTimeFormat(locale, { month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' }).format(new Date(ms));
}

// "build-70-abc1234" -> "Build 70", the same short form the Upload tab uses.
export function buildLabel(tag) {
  const m = /^build-(\d+)(?=-|$)/.exec(tag || '');
  return m ? `Build ${m[1]}` : String(tag || '');
}

// What the tab says about a result: a one-line summary and any notices.
//   { detail, notices: [{ kind, text }] }
// 'cached' is the saved download shown while a new one is on its way.
export function describe(result, tag, locale) {
  const label = buildLabel(tag) || 'Latest build';
  const when = whenText(result.fetched, locale);
  switch (result.status) {
    case 'cached':
      return { detail: `${label}, saved ${when}`, notices: [] };
    case 'fresh':
      return { detail: `${label}, updated ${when}`, notices: [] };
    case 'offline': {
      const text = result.reason === 'server'
        ? `Couldn't reach the map service. Showing data from ${when}`
        : `Offline, showing data from ${when}`;
      return { detail: label, notices: [{ kind: 'warn', text }] };
    }
    case 'offline-empty': {
      const text = result.reason === 'server'
        ? "Couldn't reach the map service, and nothing is saved on this device yet."
        : 'Offline, and nothing is saved on this device yet.';
      return { detail: label, notices: [{ kind: 'warn', text }] };
    }
    case 'unauthorized':
      return { detail: '', notices: [{ kind: 'bad', text: 'You were signed out. Sign in again to see the map.' }] };
    default:
      return { detail: '', notices: [] };
  }
}
