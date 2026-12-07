// The Map tab's "Share with an Alliance Partner" panel. It lists the partner teams, adds,
// updates and removes them through the server (the session cookie signs the calls), lets the owner
// tick which routes each team may see, and copies each team's link and message. Nothing is asked
// of the server until the panel is opened.
import {
  CODE_MIN, DEFAULT_ROUTE_IDS, buildText, checkCode, checkName, dateText, isGuessable, isReleaseTag,
  normalCode, partnerLink, partnersCall, randomCode, shareMessage,
} from './partnerdata.js';

const $ = (id) => document.getElementById(id);
const RECHECK_MS = 20000;
export const NEW_PASSWORD_TEXT = 'This password no longer works. Set a new one of at least 8 characters.';

// viewedTag(): the build the map is showing, or null. onUnauthorized(message): the session ended.
export function initShare({ viewedTag, onUnauthorized }) {
  const el = {
    panel: $('map-share'), disc: $('share-disc'), msgs: $('share-msgs'), list: $('share-list'), empty: $('share-empty'),
    form: $('share-form'), name: $('share-name'), code: $('share-code'), codeHint: $('share-code-hint'), build: $('share-build'),
    formHint: $('share-form-hint'), add: $('share-add'), routes: $('share-routes'), routesWrap: $('share-routes-wrap'),
  };
  const S = { suggested: '', teams: null, choices: [], loaded: 0, busy: false, confirm: null, codeEdited: false, routesEdited: false, formRoutes: null, copied: null, copyTimer: 0 };
  const fetchFn = (u, init) => fetch(u, init);

  /* ----- talking to the server ----- */

  async function call(opts) {
    const r = await partnersCall({ ...opts, fetchFn });
    if (r.unauthorized) onUnauthorized(r.message);
    if (r.ok && r.routeChoices.length) S.choices = r.routeChoices;
    return r;
  }

  function note(kind, text) {
    el.msgs.textContent = '';
    if (!text) return;
    const li = document.createElement('li');
    li.className = 'line';
    li.dataset.kind = kind;
    const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
    svg.setAttribute('class', 'ico');
    svg.setAttribute('aria-hidden', 'true');
    const use = document.createElementNS('http://www.w3.org/2000/svg', 'use');
    use.setAttribute('href', kind === 'good' ? '#i-check' : '#i-warn');
    svg.appendChild(use);
    const span = document.createElement('span');
    span.textContent = text;
    li.append(svg, span);
    el.msgs.appendChild(li);
  }

  function setBusy(on) {
    S.busy = on;
    el.add.disabled = on;
    el.list.querySelectorAll('button, input').forEach((b) => { if (!b.dataset.copy) b.disabled = on; });
  }

  async function refresh({ force = false } = {}) {
    if (S.busy || (!force && S.teams && Date.now() - S.loaded < RECHECK_MS)) return;
    setBusy(true);
    const r = await call({ method: 'GET' });
    setBusy(false);
    if (r.ok) { S.teams = r.teams; S.loaded = Date.now(); note('', ''); } else note('bad', r.message);
    render();
  }

  /* ----- the list ----- */

  const button = (text, data, cls = 'btn bordered') => {
    const b = document.createElement('button');
    b.type = 'button';
    b.className = cls;
    b.textContent = text;
    Object.assign(b.dataset, data);
    return b;
  };

  // One tickbox per route the newest prediction has, plus any route a team already has that it no longer lists,
  // so an old one can still be unticked. `data` tells the change handler whose boxes these are.
  function routeBoxes(selected, data, label) {
    const box = document.createElement('div');
    box.className = 'routes';
    box.setAttribute('role', 'group');
    box.setAttribute('aria-label', label);
    const have = new Set(selected);
    const known = new Set(S.choices.map((c) => c.id));
    const items = [...S.choices, ...selected.filter((id) => !known.has(id)).map((id) => ({ id, name: id }))];
    if (!items.length) box.hidden = true;
    for (const c of items) {
      const l = document.createElement('label');
      l.className = 'check';
      const input = document.createElement('input');
      input.type = 'checkbox';
      input.value = c.id;
      input.checked = have.has(c.id);
      Object.assign(input.dataset, data);
      const text = document.createElement('span');
      text.textContent = c.name;
      l.append(input, text);
      box.appendChild(l);
    }
    return box;
  }

  const ticked = (container) => [...container.querySelectorAll('input[type="checkbox"]')].filter((b) => b.checked).map((b) => b.value);

  function renderFormRoutes() {
    const first = S.formRoutes === null;
    const selected = first ? defaultRoutes() : S.formRoutes;
    el.routes.textContent = '';
    el.routes.appendChild(routeBoxes(selected, { form: '1' }, 'Routes this team can see'));
    el.routesWrap.hidden = !S.choices.length;
  }
  // New teams start with the match autonomous only; the owner ticks more.
  const defaultRoutes = () => {
    const ids = S.choices.map((c) => c.id).filter((id) => DEFAULT_ROUTE_IDS.includes(id));
    return ids.length ? ids : [...DEFAULT_ROUTE_IDS];
  };

  function render() {
    renderBuilds();
    if (!S.routesEdited) { S.formRoutes = null; renderFormRoutes(); }
    const teams = S.teams || [];
    el.empty.hidden = !(S.teams && !teams.length);
    el.list.textContent = '';
    teams.forEach((t, i) => {
      const li = document.createElement('li');
      const head = document.createElement('div');
      head.className = 'share-head';
      const name = document.createElement('p');
      name.className = 'share-name';
      name.textContent = t.name;
      head.append(name);

      const meta = document.createElement('p');
      meta.className = 'caption share-meta';
      const pw = document.createElement('span');
      pw.className = 'pw';
      pw.textContent = t.code;
      // Each part is one piece, so a narrow phone breaks the line between them, never inside "Newest build" or a date.
      const piece = (text) => {
        const s = document.createElement('span');
        s.className = 'nowrap';
        s.textContent = text;
        return s;
      };
      if (!t.needsNewPassword) meta.append('Password ', pw, ' · ');
      meta.append(piece(buildText(t.build)));
      if (t.added) meta.append(' · ', piece(`Added ${dateText(t.added)}`));
      if (!t.needsNewPassword && isGuessable(t.code, t.name)) {
        const w = document.createElement('span');
        w.dataset.kind = 'warn';
        w.className = 'nowrap';
        w.textContent = ' · easy to guess';
        meta.append(w);
      }
      li.append(head, meta);
      if (t.needsNewPassword) {
        const bad = document.createElement('p');
        bad.className = 'line';
        bad.dataset.kind = 'bad';
        bad.setAttribute('role', 'alert');
        bad.textContent = NEW_PASSWORD_TEXT;
        li.append(bad);
      }
      li.append(routeBoxes(t.routes, { team: String(i) }, `Routes ${t.name} can see`));

      if (S.confirm === t.name) {
        const box = document.createElement('div');
        box.className = 'share-confirm';
        box.setAttribute('role', 'group');
        box.setAttribute('aria-label', `Remove ${t.name}`);
        const text = document.createElement('span');
        text.textContent = `Remove ${t.name}? Their password stops working within a minute.`;
        // Cancel sits where the Remove link was, so a second tap there undoes the first instead of removing.
        const btns = document.createElement('span');
        btns.className = 'share-confirm-btns';
        btns.append(button('Remove', { remove: String(i) }, 'btn danger-fill'), button('Cancel', { cancel: '1' }));
        box.append(text, btns);
        li.append(box);
      } else {
        const row = document.createElement('div');
        row.className = 'share-actions';
        const grow = document.createElement('span');
        grow.className = 'grow';
        // The message has the link and the password, so it is the one to send; the link alone is the fallback.
        const copyMsg = button(S.copied === `msg-${i}` ? 'Copied' : 'Copy Message', { copy: 'msg', i: String(i) }, 'btn bordered accent-text primary');
        const copyLink = button(S.copied === `link-${i}` ? 'Copied' : 'Copy Link', { copy: 'link', i: String(i) });
        copyMsg.setAttribute('aria-label', `Copy Message for ${t.name}`);
        copyLink.setAttribute('aria-label', `Copy Link for ${t.name}`);
        const rm = button('Remove', { ask: String(i) }, 'link danger');
        rm.setAttribute('aria-label', `Remove ${t.name}`);
        if (t.needsNewPassword) {
          const fix = button('Set New Password', { edit: String(i) }, 'btn bordered accent-text primary');
          fix.setAttribute('aria-label', `Set a new password for ${t.name}`);
          row.append(fix, grow, rm);
        } else row.append(copyMsg, copyLink, grow, rm);
        li.append(row);
      }
      el.list.appendChild(li);
    });
    paintForm();
  }

  function renderBuilds() {
    const tag = viewedTag();
    const want = isReleaseTag(tag) ? [[tag, `${buildText(tag)}, the one on this map`], ['latest', 'Always the newest build']] : [['latest', 'Always the newest build']];
    const now = Array.from(el.build.options || []).map((o) => o.value).join(',');
    if (now === want.map((w) => w[0]).join(',')) return;
    el.build.textContent = '';
    for (const [value, label] of want) {
      const o = document.createElement('option');
      o.value = value;
      o.textContent = label;
      el.build.appendChild(o);
    }
  }

  // The button says Update when the name is already on the list, and the hint says when a password is easy to guess.
  function paintForm() {
    const name = checkName(el.name.value).value.toLowerCase();
    const known = !!name && (S.teams || []).some((t) => t.name.toLowerCase() === name);
    el.add.textContent = known ? 'Update Team' : 'Add Team';
    const code = normalCode(el.code.value);
    const short = code.length > 0 && code.length < CODE_MIN;
    const easy = !short && code.length >= CODE_MIN && isGuessable(code, el.name.value);
    el.codeHint.hidden = !(short || easy);
    el.codeHint.textContent = short ? `Use at least ${CODE_MIN} characters.` : easy ? 'Anyone at the event could guess this. A longer password is safer.' : '';
  }

  // The existing update path: the team's name goes into the form with an empty password, ready for a new one.
  function startEdit(t) {
    if (!t) return;
    el.name.value = t.name;
    el.code.value = '';
    S.codeEdited = true;
    el.formHint.hidden = true;
    paintForm();
    note('warn', NEW_PASSWORD_TEXT);
    el.disc.open = true;
    el.code.focus();
  }

  /* ----- copying ----- */

  async function copyText(text) {
    try {
      if (navigator.clipboard && navigator.clipboard.writeText) { await navigator.clipboard.writeText(text); return true; }
    } catch { /* try the older way */ }
    try {
      const area = document.createElement('textarea');
      area.value = text;
      area.setAttribute('readonly', '');
      area.style.position = 'fixed';
      area.style.opacity = '0';
      document.body.appendChild(area);
      area.select();
      const ok = document.execCommand('copy');
      area.remove();
      return ok;
    } catch { return false; }
  }

  async function onCopy(kind, i) {
    const t = (S.teams || [])[i];
    if (!t) return;
    const text = kind === 'link' ? partnerLink(location.origin) : shareMessage(t.code, partnerLink(location.origin));
    if (await copyText(text)) {
      S.copied = `${kind === 'link' ? 'link' : 'msg'}-${i}`;
      note('good', kind === 'link' ? `Copied the link for ${t.name}.` : `Copied the message for ${t.name}. Paste it to them.`);
      clearTimeout(S.copyTimer);
      S.copyTimer = setTimeout(() => { S.copied = null; render(); }, 1800);
    } else {
      note('warn', `Couldn't copy here. Send them ${partnerLink(location.origin)} with the password ${t.code}.`);
    }
    renderKeepingFocus(`[data-copy="${kind}"][data-i="${i}"]`);
  }

  function renderKeepingFocus(selector) {
    render();
    const b = el.list.querySelector(selector);
    if (b) b.focus();
  }

  /* ----- removing ----- */

  async function onRemove(i) {
    const t = (S.teams || [])[i];
    if (!t || S.busy) return;
    setBusy(true);
    const r = await call({ method: 'DELETE', name: t.name });
    setBusy(false);
    S.confirm = null;
    if (r.ok) {
      S.teams = r.teams; S.loaded = Date.now();
      note('good', `Removed ${t.name}. Their password stops working within a minute.`);
    } else if (r.status === 404) {
      await refresh({ force: true });
      note('warn', `${t.name} was already off the list.`);
    } else note('bad', r.message);
    render();
    const next = el.list.querySelectorAll('[data-ask]')[Math.min(i, (S.teams || []).length - 1)];
    (next || el.name).focus();
  }

  el.list.addEventListener('click', (e) => {
    const b = e.target && e.target.closest ? e.target.closest('button') : null;
    if (!b || !el.list.contains(b)) return;
    if (b.dataset.copy) { onCopy(b.dataset.copy, +b.dataset.i); return; }
    if (b.dataset.edit) { startEdit((S.teams || [])[+b.dataset.edit]); return; }
    if (b.dataset.ask) {
      S.confirm = (S.teams || [])[+b.dataset.ask]?.name || null;
      renderKeepingFocus('[data-cancel]');
      return;
    }
    if (b.dataset.cancel) {
      const i = (S.teams || []).findIndex((t) => t.name === S.confirm);
      S.confirm = null;
      renderKeepingFocus(`[data-ask="${i}"]`);
      return;
    }
    if (b.dataset.remove) onRemove(+b.dataset.remove);
  });
  // A tick on a team's list saves at once: the whole team goes back with the new set of routes.
  el.list.addEventListener('change', async (e) => {
    const box = e.target;
    if (!box || box.type !== 'checkbox' || box.dataset.team === undefined || S.busy) return;
    const t = (S.teams || [])[+box.dataset.team];
    if (!t) return;
    // The stored password no longer works and the server refuses it, so a tick is never sent with it.
    if (t.needsNewPassword) { render(); startEdit(t); return; }
    const routes = ticked(box.closest('.routes'));
    setBusy(true);
    const r = await call({ method: 'POST', body: { name: t.name, code: t.code, build: t.build, routes } });
    setBusy(false);
    if (r.ok) { S.teams = r.teams; S.loaded = Date.now(); note('good', `Saved the routes ${t.name} can see.`); } else note('bad', r.message);
    render();
  });
  el.list.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && S.confirm) {
      const i = (S.teams || []).findIndex((t) => t.name === S.confirm);
      S.confirm = null;
      renderKeepingFocus(`[data-ask="${i}"]`);
    }
  });

  /* ----- adding ----- */

  el.name.addEventListener('input', () => {
    // A new team starts with a random password, kept while the name is typed. Nothing is suggested before a name.
    if (!S.codeEdited) {
      if (!el.name.value.trim()) { S.suggested = ''; el.code.value = ''; }
      else { if (!S.suggested) S.suggested = randomCode(undefined, el.name.value); el.code.value = S.suggested; }
    }
    el.formHint.hidden = true;
    paintForm();
  });
  el.code.addEventListener('input', () => {
    S.codeEdited = el.code.value !== '';
    el.formHint.hidden = true;
    paintForm();
  });

  el.routes.addEventListener('change', () => {
    S.routesEdited = true;
    S.formRoutes = ticked(el.routes);
  });

  el.form.addEventListener('submit', async (e) => {
    e.preventDefault();
    if (S.busy) return;
    const name = checkName(el.name.value);
    const code = checkCode(el.code.value);
    const problem = !name.ok ? [name.message, el.name] : !code.ok ? [code.message, el.code] : null;
    if (problem) {
      el.formHint.textContent = problem[0];
      el.formHint.hidden = false;
      problem[1].focus();
      return;
    }
    setBusy(true);
    // A new team gets the ticked routes. A team already on the list keeps its own unless these boxes were touched.
    const known = (S.teams || []).some((t) => t.name.toLowerCase() === name.value.toLowerCase());
    const body = { name: name.value, code: code.value, build: el.build.value || 'latest' };
    if (S.choices.length && (!known || S.routesEdited)) body.routes = ticked(el.routes);
    const r = await call({ method: 'POST', body });
    setBusy(false);
    if (!r.ok) {
      el.formHint.textContent = r.message;
      el.formHint.hidden = false;
      render();
      return;
    }
    const updated = r.status === 200;
    S.teams = r.teams; S.loaded = Date.now();
    el.name.value = ''; el.code.value = ''; S.codeEdited = false; S.routesEdited = false; S.suggested = '';
    note('good', `${updated ? 'Updated' : 'Added'} ${name.value}. Copy the message and send it to them.`);
    render();
    const i = S.teams.findIndex((t) => t.name.toLowerCase() === name.value.toLowerCase());
    const target = el.list.querySelector(`[data-copy="msg"][data-i="${i}"]`);
    if (target) target.focus();
  });

  el.disc.addEventListener('toggle', () => { if (el.disc.open) refresh(); });

  return {
    // Shown once the page is signed in; hiding it drops the old list.
    setVisible(on) {
      if (el.panel.hidden === !on) return;
      el.panel.hidden = !on;
      S.teams = null; S.loaded = 0; S.confirm = null;
      el.list.textContent = '';
      note('', '');
      if (on && el.disc.open) refresh();
    },
    // The map moved to another build, so the build choice follows it.
    sync() { if (!el.panel.hidden) renderBuilds(); },
  };
}
