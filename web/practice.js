// The Practice tab: the driver simulator in a frame, full screen, and what to say while it can't be shown.
// The simulator is one private page the server hands out to a signed-in team member at /practice. It is not one of
// this app's files. sw.js keeps a copy for offline once it has been opened, and signing out deletes that copy.
// It is only in the page while this tab is showing and the uploader is not talking to the robot, so an upload never
// shares the computer with it.
// It stands on its own: it watches which tab is showing, and nothing else in the app knows of it or waits for it.
import { goToLogin } from './net.js';

export const PAGE = '/practice';
export const SAVED_IN = 'scourge-practice'; // the cache sw.js keeps the page in
const PAD_KEY = 'scourge-pad';
const ANSWER_MS = 8000; // a server that takes longer than this counts as no connection
const WORKER_MS = 2500; // how long to wait for the service worker on a device's first visit

// The page this device already has, or null.
async function savedPage() {
  try { return typeof caches === 'undefined' ? null : (await (await caches.open(SAVED_IN)).match(PAGE)) || null; } catch { return null; }
}

// Asks the server about the simulator without downloading it.
// state: open, signin, none (not put on the server yet), offline (no connection and no saved copy) or error.
export async function askServer({ fetchFn = (u, i) => fetch(u, i), saved = savedPage, waitMs = ANSWER_MS } = {}) {
  const stop = new AbortController();
  const timer = setTimeout(() => stop.abort(), waitMs);
  let res = null;
  try {
    res = await fetchFn(PAGE, { method: 'HEAD', credentials: 'same-origin', cache: 'no-store', signal: stop.signal });
  } catch { /* no connection */ } finally { clearTimeout(timer); }
  if (res && res.ok) return { state: 'open', updated: res.headers.get('Last-Modified') };
  if (res && res.status === 401) return { state: 'signin' };
  if (res && res.status === 404) return { state: 'none' };
  const copy = await saved();
  if (copy) return { state: 'open', updated: copy.headers.get('Last-Modified') };
  return { state: res ? 'error' : 'offline' };
}

const day = (updated) => {
  const d = new Date(updated ?? NaN);
  return Number.isNaN(d.getTime()) ? '' : d.toLocaleDateString('en-US', { month: 'short', day: 'numeric', year: 'numeric' });
};

export function noteFor(state, updated = null) {
  switch (state) {
    case 'open': return `${day(updated) ? `Simulator from ${day(updated)}. ` : ''}Your runs are saved in this browser only.`;
    case 'busy': return 'The uploader is working with the robot. The simulator opens when that is done.';
    case 'none': return "The simulator isn't on the server yet.";
    case 'offline': return "No internet, and this device hasn't opened the simulator before. Open it once with internet, then it works offline too.";
    case 'error': return "The simulator didn't open. Try again.";
    default: return 'Opening the simulator…';
  }
}

function start() {
  const $ = (id) => document.getElementById(id);
  const el = { note: $('practice-note'), card: $('practice-card'), full: $('practice-full'), retry: $('practice-retry'), exit: $('practice-exit'), page: $('page') };
  let showing = false;
  let turn = 0; // a slow answer from an earlier opening is dropped
  let frame = null;
  let lock = null;

  const busy = () => document.body.dataset.busy === 'true'; // set by app.js

  function say(state, updated) {
    el.card.dataset.state = state;
    el.note.textContent = noteFor(state, updated);
    el.retry.hidden = !['none', 'offline', 'error'].includes(state);
    el.full.hidden = !el.retry.hidden;
    el.full.disabled = state !== 'open';
  }

  // Driving with a controller doesn't count as using the computer, so its screen would go dark in the middle of a run.
  async function stayAwake() {
    if (!frame || lock || document.visibilityState !== 'visible') return;
    try {
      const got = await navigator.wakeLock.request('screen');
      if (!frame || lock) { got.release(); return; }
      lock = got;
      got.addEventListener('release', () => { if (lock === got) lock = null; });
    } catch { /* not in this browser, or not on battery */ }
  }

  function fill(on) {
    if (on) el.card.dataset.filled = 'true'; else delete el.card.dataset.filled;
    el.exit.hidden = !on;
  }

  function close() {
    turn += 1;
    fill(false);
    if (frame) { frame.remove(); frame = null; }
    if (lock) { lock.release().catch(() => {}); lock = null; }
  }

  async function open() {
    close();
    const mine = turn;
    if (busy()) { say('busy'); return; }
    say('loading');
    // The worker is what keeps the offline copy, so on the first visit it gets a moment to start.
    if (navigator.serviceWorker) await Promise.race([navigator.serviceWorker.ready, new Promise((r) => setTimeout(r, WORKER_MS))]);
    const answer = await askServer();
    if (mine !== turn) return;
    if (answer.state === 'signin') { goToLogin(); return; }
    if (answer.state !== 'open') { say(answer.state); return; }
    // A new frame each time: pointing an old one at a page would put a step into the browser's Back button.
    frame = document.createElement('iframe');
    frame.title = 'Driver simulator';
    frame.allow = 'gamepad; fullscreen';
    frame.src = PAGE;
    frame.addEventListener('load', () => {
      if (mine !== turn) return;
      let there = false;
      try { there = frame.contentDocument.scripts.length > 0; } catch { /* the browser's own error page */ }
      if (!there) { close(); say('error'); return; }
      say('open', answer.updated);
      stayAwake();
    });
    el.card.prepend(frame);
  }

  // The controller the steps are for, remembered for the next visit.
  try { document.querySelector(`#pads input[value="${localStorage.getItem(PAD_KEY)}"]`).checked = true; } catch { /* the first one then */ }
  $('pads').addEventListener('change', (e) => { try { localStorage.setItem(PAD_KEY, e.target.value); } catch { /* only for this visit */ } });

  el.retry.addEventListener('click', open);
  el.full.addEventListener('click', async () => {
    if (!frame) return;
    frame.focus(); // so the keyboard drives at once
    try { await frame.requestFullscreen(); } catch { fill(true); } // iPhones have no full screen for a page
  });
  el.exit.addEventListener('click', () => { fill(false); el.full.focus(); });
  document.addEventListener('visibilitychange', stayAwake);
  // Runs on every change of the tab or of what the uploader is doing. app.js writes its mark each time it draws
  // itself, so only a real change may open or close anything.
  let was = busy();
  function follow() {
    const [tab, now] = [el.page.dataset.tab === 'practice', busy()];
    if (tab === showing && now === was) return;
    [showing, was] = [tab, now];
    if (tab) open(); else close();
  }
  const watch = new MutationObserver(follow);
  watch.observe(document.body, { attributes: true, attributeFilter: ['data-busy'] });
  watch.observe(el.page, { attributes: true, attributeFilter: ['data-tab'] });
  follow();
}

if (typeof document !== 'undefined' && document.getElementById('practice-card')) start();
