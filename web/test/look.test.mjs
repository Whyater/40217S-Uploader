// The robots' looks and their switch (look.js, look.css): what is remembered, what a page shows before the app has
// started, when pictures are fetched, and that switching it off leaves nothing of it behind.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { readFileSync, existsSync, statSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { join } from 'node:path';

const ROOT = fileURLToPath(new URL('..', import.meta.url));
const read = (n) => readFileSync(join(ROOT, n), 'utf8');

// Runs look.js the way the page's <head> does, on a pretend page.
function page({ stored = {}, broken = false, failPictures = false, frame = null, picker = null, toggle = null } = {}) {
  const root = { dataset: {} };
  const metas = [{ content: '#ECECEC' }, { content: '#1E1E1E' }];
  const asked = [];
  const store = { ...stored };
  const localStorage = {
    getItem(k) { if (broken) throw new Error('blocked'); return k in store ? store[k] : null; },
    setItem(k, v) { if (broken) throw new Error('blocked'); store[k] = String(v); },
  };
  let parsed; let seen;
  class MutationObserver { constructor(fn) { seen = fn; } observe() {} }
  const document = {
    documentElement: root,
    querySelectorAll: (q) => (q === 'meta[name="theme-color"]' ? metas : []),
    getElementById: (id) => ({ 'map-frame': frame, robots: picker, look: toggle })[id] || null,
    readyState: 'loading',
    addEventListener: (type, fn) => { if (type === 'DOMContentLoaded') parsed = fn; },
    fonts: { load: async (f) => { asked.push(f); if (failPictures) throw new Error('no font'); } },
  };
  class Image { set src(u) { asked.push(u); } async decode() { if (failPictures) throw new Error('no picture'); } }
  const g = {};
  new Function('globalThis', 'document', 'localStorage', 'Image', 'MutationObserver', read('look.js'))(g, document, localStorage, Image, MutationObserver);
  return { look: g.scourgeLook, root, metas, asked, store, parsed: () => parsed(), drawn: (robot) => { picker.dataset.robot = robot; seen(); } };
}

test('a new device starts with the themes on, as Meteor', () => {
  const p = page();
  assert.equal(p.root.dataset.look, 'on');
  assert.equal(p.root.dataset.robot, 'Meteor');
});

test('a remembered robot and a remembered "off" are there before the app starts', () => {
  assert.equal(page({ stored: { 'scourge-look-robot': 'Supernova' } }).root.dataset.robot, 'Supernova');
  assert.equal(page({ stored: { 'scourge-look': 'off' } }).root.dataset.look, 'off');
  assert.equal(page({ stored: { 'scourge-look-robot': 'Nova' } }).root.dataset.robot, 'Meteor', 'a robot this app does not know');
});

test('the switch takes effect at once and is remembered', async () => {
  const p = page();
  await p.look.set(false);
  assert.equal(p.root.dataset.look, 'off');
  assert.equal(page({ stored: p.store }).root.dataset.look, 'off');
  await p.look.set(true);
  assert.equal(p.root.dataset.look, 'on');
  assert.equal(page({ stored: p.store }).root.dataset.look, 'on');
});

test('picking a robot changes the theme and is remembered for the next start', () => {
  const p = page();
  p.look.robot('Chronos');
  assert.equal(p.root.dataset.robot, 'Chronos');
  assert.equal(page({ stored: p.store }).root.dataset.robot, 'Chronos');
});

test('it follows any version of the app: the robot is read off the picker, the switch is wired here', async () => {
  let flip;
  const toggle = { checked: true, addEventListener: (type, fn) => { flip = fn; } };
  const p = page({ stored: { 'scourge-look': 'off' }, picker: { dataset: { robot: 'Meteor' } }, toggle });
  p.parsed();
  assert.equal(toggle.checked, false, 'the switch shows what is remembered');
  p.drawn('Chronos');
  assert.equal(p.root.dataset.robot, 'Chronos');
  toggle.checked = true;
  flip();
  assert.equal(p.root.dataset.look, 'on');
  await new Promise((r) => setTimeout(r, 5));
  assert.equal(p.root.dataset.art, 'on', 'the app has drawn itself, so pictures may come');
});

test('a page without the switch or the picker is no trouble', () => page().parsed());

test('the picked robot has its ground with the first pictures, the others follow for later and offline', async () => {
  const p = page({ stored: { 'scourge-look-robot': 'Chronos' } });
  await p.look.ready();
  assert.ok(p.asked.indexOf('look/chronos-ground.jpg') < p.asked.indexOf('look/meteor-ground.jpg'));
  assert.ok(p.asked.includes('look/supernova-ground.jpg'));
});

test('without round() the robot buttons still have a gap', () => {
  assert.match(css, /grid-template-columns: repeat\(3, calc\(\(100% - 12px\) \/ 3\)\);/);
});

test('blocked storage: the switch still works for this visit', async () => {
  const p = page({ broken: true });
  assert.equal(p.root.dataset.look, 'on');
  await p.look.set(false);
  p.look.robot('Supernova');
  assert.equal(p.root.dataset.look, 'off');
  assert.equal(p.root.dataset.robot, 'Supernova');
});

test('pictures and font are fetched only once the app says it works, and never while the switch is off', async () => {
  const p = page();
  assert.deepEqual(p.asked, []);
  assert.equal(p.root.dataset.art, undefined);
  await p.look.ready();
  assert.equal(p.root.dataset.art, 'on');
  assert.ok(p.asked.includes('look/meteor.jpg') && p.asked.includes('look/chronos.jpg') && p.asked.includes('look/supernova.jpg'));

  const off = page({ stored: { 'scourge-look': 'off' } });
  await off.look.ready();
  off.look.robot('Supernova');
  assert.deepEqual(off.asked, []);
  assert.equal(off.root.dataset.art, undefined);
  await off.look.set(true);
  assert.equal(off.root.dataset.art, 'on', 'switched on later: fetched then');
  assert.ok(off.asked.length > 0);
});

test('switched on before the app works: still waits for it', async () => {
  const p = page({ stored: { 'scourge-look': 'off' } });
  await p.look.set(true);
  assert.deepEqual(p.asked, []);
  await p.look.ready();
  assert.equal(p.root.dataset.art, 'on');
});

test('switched off while the pictures are coming: they are not used', async () => {
  const p = page();
  const coming = p.look.ready();
  await p.look.set(false);
  await coming;
  assert.equal(p.root.dataset.art, undefined);
});

test('pictures that do not load stop nothing', async () => {
  const p = page({ failPictures: true });
  await p.look.ready();
  assert.equal(p.root.dataset.look, 'on');
});

test("the phone's bar is black with the themes and today's colors without", async () => {
  const p = page();
  assert.deepEqual(p.metas.map((m) => m.content), ['#000000', '#000000']);
  await p.look.set(false);
  assert.deepEqual(p.metas.map((m) => m.content), ['#ECECEC', '#1E1E1E']);
});

test('the route map goes dark with the themes, and back to following the phone without them', async () => {
  const media = { mediaText: '(prefers-color-scheme: dark)' };
  const wide = { mediaText: '(max-width: 719px)' };
  const doc = { documentElement: { style: {} }, styleSheets: [{ cssRules: [{ media }, { media: wide }, {}] }] };
  const p = page({ frame: { contentDocument: doc } });
  p.look.map();
  assert.equal(media.mediaText, 'all');
  assert.equal(wide.mediaText, '(max-width: 719px)', 'other rules stay');
  assert.equal(doc.documentElement.style.colorScheme, 'dark');
  await p.look.set(false);
  assert.equal(media.mediaText, '(prefers-color-scheme: dark)');
  assert.equal(doc.documentElement.style.colorScheme, '');
});

/* ---------- look.css ---------- */

const css = read('look.css').replace(/\/\*[\s\S]*?\*\//g, '');

test('every rule of look.css hangs on the switch being on', () => {
  // Split into rules; @media wrappers are opened up, @font-face fetches nothing by itself.
  const flat = css.replace(/@font-face\s*\{[^}]*\}/g, '').replace(/@media[^{]+\{((?:[^{}]*\{[^{}]*\})*)\s*\}/g, '$1');
  const selectors = [...flat.matchAll(/([^{}]+)\{[^{}]*\}/g)].flatMap((m) => m[1].split(/,(?![^(]*\))/).map((s) => s.trim()).filter(Boolean));
  assert.ok(selectors.length > 60, `found ${selectors.length}`);
  for (const s of selectors) assert.match(s, /^(:root)?\[data-look="on"\]/, s);
});

test('look.css asks for a picture or the font only after the app says it works', () => {
  for (const m of css.matchAll(/([^{}]+)\{([^{}]*)\}/g)) {
    if (m[1].includes('@font-face')) continue;
    if (/url\(|"Archivo"/.test(m[2])) assert.match(m[1], /\[data-art="on"\]/, m[1].trim());
  }
});

test('one rule for corners: pills to press, boxes to hold, and inside a box the outer corner less the gap', () => {
  const allowed = new Set(['999px', 'var(--box)', 'calc(var(--box) - var(--panel-inset))', 'calc(var(--hit) / 2 + 5px)', '0']);
  const used = [...css.matchAll(/border-radius:\s*([^;]+);/g)].map((m) => m[1].trim());
  assert.ok(used.length > 8);
  for (const r of used) assert.ok(allowed.has(r), `border-radius: ${r}`);
  for (const prop of ['--box', '--panel-inset', '--panel-stack', '--section', '--line', '--line-small']) {
    for (const m of css.matchAll(new RegExp(`${prop}:\\s*([^;]+);`, 'g'))) assert.match(m[1], /^\d+px$/, `${prop} is whole pixels`);
  }
});

// WCAG contrast.
const lum = (h) => { const c = [1, 3, 5].map((i) => parseInt(h.slice(i, i + 2), 16) / 255).map((v) => (v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4)); return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]; };
const contrast = (a, b) => { const [x, y] = [lum(a), lum(b)].sort((p, q) => q - p); return (x + 0.05) / (y + 0.05); };
const vars = (sel) => {
  const at = css.indexOf(`${sel} {`);
  assert.ok(at >= 0, sel);
  return Object.fromEntries([...css.slice(at).split('}')[0].matchAll(/--([\w-]+):\s*(#[0-9A-Fa-f]{6})\b/g)].map((m) => [m[1], m[2]]));
};
const COMMON = vars(':root[data-look="on"]');

for (const robot of ['Meteor', 'Chronos', 'Supernova']) {
  test(`${robot}: every text can be read on what is behind it`, () => {
    const own = vars(`:root[data-look="on"][data-robot="${robot}"]`);
    const v = { ...COMMON, black: '#000000', ...own };
    const pairs = [
      ['text', 'black'], ['text', 'panel-top'], ['text', 'control'], ['text', 'seg-thumb'], ['text-2', 'black'], ['text-2', 'panel-top'], ['text-2', 'seg-bg'],
      ['accent', 'black'], ['accent', 'panel-top'], ['accent', 'control'], ['on-fill', 'fill-top'], ['on-fill', 'accent-fill'], ['on-fill', 'fill-low'],
      ['good', 'black'], ['good', 'panel-top'], ['warn', 'black'], ['warn', 'panel-top'], ['bad', 'black'], ['bad', 'panel-top'], ['knock', 'bad'],
    ];
    for (const [a, b] of pairs) {
      assert.ok(v[a] && v[b], `${a} and ${b} have a color`);
      assert.ok(contrast(v[a], v[b]) >= 4.5, `${a} on ${b}: ${contrast(v[a], v[b]).toFixed(2)}`);
    }
    for (const same of ['good', 'warn', 'bad']) assert.equal(same in own, false, `${same} means the same with every robot`);
  });
}

/* ---------- the page and the offline copy ---------- */

test('look.js runs in the head, before anything is drawn; the switch sits in Details', () => {
  const html = read('index.html');
  const head = html.slice(0, html.indexOf('</head>'));
  assert.match(head, /<script src="look\.js"><\/script>/, 'a plain script, not deferred');
  assert.ok(head.indexOf('look.js') > head.lastIndexOf('theme-color'), 'after the bar colors it changes');
  const details = html.slice(html.indexOf('id="details"'), html.indexOf('id="phone"'));
  assert.match(details, /<input type="checkbox" role="switch" id="look"/);
});

test('the offline copy has the look, and pictures stay small', () => {
  const list = (name) => JSON.parse(`[${new RegExp(`const ${name} = \\[([\\s\\S]*?)\\];`).exec(read('sw.js'))[1].replace(/'/g, '"').replace(/,\s*$/, '')}]`);
  const [shell, extra] = [list('SHELL'), list('LOOK')];
  const urls = [...read('look.css').matchAll(/url\("([^"]+)"\)/g)].map((m) => m[1]);
  assert.equal(urls.length, 7);
  let pictures = 0;
  for (const u of ['look.css', 'look.js', ...urls]) {
    assert.ok(existsSync(join(ROOT, u)), `${u} exists`);
    assert.ok((urls.includes(u) ? extra : shell).includes(`./${u}`), `${u} is kept for offline`);
    if (urls.includes(u)) assert.equal(shell.includes(`./${u}`), false, `${u} is not fetched ahead, the switch may be off`);
    if (u.endsWith('.jpg')) pictures += statSync(join(ROOT, u)).size;
  }
  assert.ok(pictures < 200_000, `${pictures} bytes`);
});

test('the partner page never gets a robot theme', () => {
  assert.doesNotMatch(read('partner.html') + read('partner.js'), /look\.(js|css)|data-look/);
});

test("the Windows app carries the same pictures, and its manifest fits", () => {
  const script = fileURLToPath(new URL('../../scripts/embed-look.mjs', import.meta.url));
  const r = spawnSync(process.execPath, [script, '--check'], { encoding: 'utf8' });
  assert.equal(r.status, 0, r.stderr);
});
