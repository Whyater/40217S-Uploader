import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import {
  partnerLink, normalCode, randomCode, CODE_ALPHABET, checkCode, checkName, isGuessable, shareMessage, buildText,
  cleanPartnerData, groupRoutes, routeName, partnerInput, fetchPartnerMap, describePartner, partnersCall, cleanTeams,
  DEFAULT_ROUTE_IDS,
} from '../partnerdata.js';

const read = (name) => readFileSync(fileURLToPath(new URL(`../${name}`, import.meta.url)), 'utf8');
const pts = (n) => Array.from({ length: n }, (_, i) => ({ t: i * 100, x: i, y: -60, h: 0 }));
const GOOD = {
  ok: true, team: 'Archive', tag: 'build-71-def5678', build: 71, generated: '2026-11-09T20:37:44.000Z',
  routes: [
    { id: 'awp-L', name: 'AWP', side: 'L', total_ms: 13050, samples: pts(3), events: [{ t: 2970, step: -1, type: 'opening' }] },
    { id: 'awp-R', name: 'AWP', side: 'R', total_ms: 13050, samples: pts(3), events: [] },
  ],
};

function fakeFetch(answer) {
  const calls = [];
  const fn = async (url, init = {}) => { calls.push({ url: String(url), init }); return answer(String(url), init); };
  fn.calls = calls;
  return fn;
}

/* ---------- names, passwords and the message ---------- */

test('passwords compare trimmed and in lower case', () => {
  assert.equal(normalCode('  Archive '), 'archive');
  assert.equal(normalCode(null), '');
});

test('the suggested password is random: 14 characters with dashes, from the clear alphabet, never the team name', () => {
  assert.equal(CODE_ALPHABET.length, 32);
  assert.equal(/[lo01]/.test(CODE_ALPHABET), false);
  const seen = new Set();
  for (let i = 0; i < 200; i += 1) {
    const c = randomCode(undefined, 'Iron Lions');
    assert.match(c, /^[a-km-np-z2-9]{4}-[a-km-np-z2-9]{4}-[a-km-np-z2-9]{4}$/);
    assert.equal(c.length, 14);
    assert.notEqual(c, 'ironlions');
    assert.equal(checkCode(c).ok, true, 'the owner form accepts it');
    seen.add(c);
  }
  assert.equal(seen.size, 200, 'different every call');
  // Every one of the 256 byte values lands on a character of the set, evenly (8 bytes each).
  const counts = new Map();
  randomCode((a) => { for (let i = 0; i < a.length; i += 1) a[i] = 37 * i; return a; });
  for (let b = 0; b < 256; b += 1) counts.set(CODE_ALPHABET[b & 31], (counts.get(CODE_ALPHABET[b & 31]) || 0) + 1);
  assert.ok([...counts.values()].every((n) => n === 8));
});

test('the panel suggests a random password and no longer derives one from the team name', () => {
  const js = read('mapshare.js');
  assert.match(js, /randomCode\(undefined, el\.name\.value\)/);
  assert.doesNotMatch(js, /defaultCode/);
  assert.doesNotMatch(read('partnerdata.js'), /export function defaultCode/);
});

test('checkCode: what the owner may set', () => {
  assert.deepEqual(checkCode(' Archive-1 '), { ok: true, value: 'archive-1', message: '' });
  assert.equal(checkCode('').ok, false);
  assert.equal(checkCode('abc').message, 'Use at least 8 characters.');
  assert.equal(checkCode('abcdefg').ok, false);
  assert.equal(checkCode('abcdefgh').ok, true);
  assert.equal(checkCode('c'.repeat(65)).ok, false);
  assert.equal(checkCode('café-1').ok, false);
  assert.equal(checkCode('c'.repeat(64)).ok, true);
});

test('checkCode: a partner typing a short code is told it did not work, not the rule', () => {
  assert.equal(checkCode('', { forPartner: true }).message, 'Enter the password 40217S gave your team.');
  assert.equal(checkCode('abc', { forPartner: true }).message, "That password didn't work. Ask the 40217S team to confirm it.");
});

test('checkName trims, folds spaces, and caps at 40', () => {
  assert.deepEqual(checkName('  Iron   Lions '), { ok: true, value: 'Iron Lions', message: '' });
  assert.equal(checkName('   ').ok, false);
  assert.equal(checkName('\u0000\u0007').ok, false);
  assert.equal(checkName('n'.repeat(41)).ok, false);
  assert.equal(checkName('n'.repeat(40)).ok, true);
});

test('isGuessable flags team names, team numbers and short words, not a long mixed code', () => {
  assert.equal(isGuessable('archive', 'Archive'), true);
  assert.equal(isGuessable('ironlions', 'Iron Lions'), true);
  assert.equal(isGuessable('1234a', 'Archive'), true);
  assert.equal(isGuessable('pizza', 'Archive'), true);
  assert.equal(isGuessable('blue-falcon-27', 'Archive'), false);
  assert.equal(isGuessable('', 'Archive'), false);
});

test('the link is the page beside this one, on whatever server hosts it', () => {
  assert.equal(partnerLink('https://scourge-results.scourge.workers.dev'), 'https://scourge-results.scourge.workers.dev/partner.html');
  assert.equal(partnerLink('https://example.test/'), 'https://example.test/partner.html');
});

test('the message has the link and the password, in the agreed words', () => {
  const link = partnerLink('https://scourge-results.scourge.workers.dev');
  assert.equal(shareMessage('archive', link), '40217S Scourge match auton\nhttps://scourge-results.scourge.workers.dev/partner.html\nPassword: archive');
  assert.ok(!shareMessage('archive', link).includes('  '), 'no double space');
  assert.ok(!shareMessage('archive', link).includes('?'), 'the password is never put in the link');
});

test('buildText', () => {
  assert.equal(buildText('build-70-abc1234'), 'Build 70');
  assert.equal(buildText('latest'), 'Newest build');
});

/* ---------- the partner's view ---------- */

test('cleanPartnerData keeps every drawable route the server sends and only the known fields', () => {
  const data = cleanPartnerData({
    ...GOOD, recorded: { sessions: [1] },
    routes: [...GOOD.routes, { id: 'skills', name: 'Skills', samples: pts(3) }, { id: 'solo-awp-L', name: 'Solo AWP', samples: pts(3) },
      { id: 'awp-L', samples: pts(3) }, { id: 'awp-R', samples: pts(1) }, { id: '../x', samples: pts(3) }, { id: 'ok', samples: 'no' }, null],
  });
  assert.deepEqual(Object.keys(data).sort(), ['build', 'generated', 'routes', 'tag', 'team']);
  assert.deepEqual(data.routes.map((r) => r.id), ['awp-L', 'awp-R', 'skills', 'solo-awp-L']);
  assert.deepEqual(Object.keys(data.routes[0]).sort(), ['events', 'id', 'name', 'samples', 'side', 'total_ms']);
  assert.equal(data.team, 'Archive');
  assert.equal(data.build, 71);
  assert.deepEqual(cleanPartnerData(null), { team: '', tag: null, build: null, generated: null, routes: [] });
  assert.equal(cleanPartnerData({ ...GOOD, tag: '../recorded' }).tag, null);
});

test("a route is labelled by its own name; the robot's plain 'AWP' becomes 'Match auton'", () => {
  assert.equal(routeName('Solo AWP'), 'Solo AWP');
  assert.equal(routeName('AWP'), 'Match auton');
  assert.equal(routeName(''), 'Match auton');
  assert.equal(routeName(undefined), 'Match auton');
  assert.equal(routeName('x'.repeat(90)).length, 60);
  assert.equal(routeName('A\u0000  B'), 'A B');
  const data = cleanPartnerData({ ...GOOD, routes: [{ id: 'skills', name: 'Skills', side: 'L', samples: pts(3) }, ...GOOD.routes] });
  assert.deepEqual(data.routes.map((r) => r.name), ['Skills', 'Match auton', 'Match auton']);
  assert.deepEqual(data.routes.map((r) => r.side), ['L', 'L', 'R']);
});

test('the route picker lists every route the server sent, a route and its mirror as one choice', () => {
  const data = cleanPartnerData({
    ...GOOD,
    routes: [...GOOD.routes, { id: 'skills', name: 'Skills', samples: pts(3) }, { id: 'solo-awp-L', name: 'Solo AWP', samples: pts(3) }, { id: 'solo-awp-R', name: 'Solo AWP', samples: pts(3) }],
  });
  const groups = groupRoutes(data.routes);
  assert.deepEqual(groups.map((g) => [g.key, g.name, g.routes.map((r) => r.id)]), [
    ['awp', 'Match auton', ['awp-L', 'awp-R']],
    ['skills', 'Skills', ['skills']],
    ['solo-awp', 'Solo AWP', ['solo-awp-L', 'solo-awp-R']],
  ]);
  assert.equal(groupRoutes(cleanPartnerData(GOOD).routes).length, 1, 'one choice means no picker');
  assert.deepEqual(groupRoutes(null), []);
});

test('partnerInput hands the map the prediction and nothing else', () => {
  const input = partnerInput(cleanPartnerData(GOOD));
  assert.deepEqual(Object.keys(input).sort(), ['csvTexts', 'mapData', 'simulated']);
  assert.equal(input.mapData, null);
  assert.deepEqual(input.csvTexts, []);
  assert.equal(input.simulated.schema, 1);
  assert.deepEqual(input.simulated.routes.map((r) => r.id), ['awp-L', 'awp-R']);
});

test('fetchPartnerMap sends the password only as a header', async () => {
  const f = fakeFetch(() => new Response(JSON.stringify(GOOD)));
  const r = await fetchPartnerMap({ code: 'archive', fetchFn: f });
  assert.equal(r.status, 'ok');
  assert.equal(f.calls.length, 1);
  assert.equal(f.calls[0].url, '/partner/map');
  assert.equal(f.calls[0].init.headers['X-Partner-Code'], 'archive');
  assert.equal(f.calls[0].init.cache, 'no-store');
});

test('fetchPartnerMap maps every answer to a status', async () => {
  const cases = [
    [() => new Response('{"ok":false,"error":"wrong password"}', { status: 401 }), 'wrong'],
    [() => new Response('{}', { status: 429 }), 'busy'],
    [() => new Response('{"ok":false}', { status: 500 }), 'server'],
    [() => new Response('<html>', { status: 200 }), 'server'],
    [() => new Response('{"ok":false}', { status: 200 }), 'server'],
    [() => { throw new TypeError('offline'); }, 'network'],
  ];
  for (const [answer, status] of cases) {
    assert.equal((await fetchPartnerMap({ code: 'archive', fetchFn: fakeFetch(answer) })).status, status);
  }
});

test('describePartner: wrong password, access removed, unreachable, nothing shared', () => {
  const ok = (routes) => ({ status: 'ok', data: { routes } });
  assert.deepEqual(describePartner(ok([1])), { screen: 'route', kind: '', text: '' });
  assert.deepEqual(describePartner(ok([])), { screen: 'none', kind: '', text: '' });
  assert.equal(describePartner({ status: 'wrong' }).text, "That password didn't work. Ask the 40217S team to confirm it.");
  const removed = describePartner({ status: 'wrong' }, { hadAccess: true, cachedAt: 1 });
  assert.equal(removed.screen, 'lock', 'a removed partner never keeps the old copy on screen');
  assert.match(removed.text, /stopped sharing/);
  const off = describePartner({ status: 'network' });
  assert.equal(off.screen, 'lock');
  assert.equal(off.text, "Couldn't load the route. Check your connection and try again.");
  const offSaved = describePartner({ status: 'network' }, { hadAccess: true, cachedAt: Date.UTC(2026, 10, 9, 20, 0), locale: 'en-US' });
  assert.equal(offSaved.screen, 'route');
  assert.match(offSaved.text, /Showing the copy from Nov 9/);
  assert.equal(describePartner({ status: 'network' }, { hadAccess: true, cachedAt: 1, cachedEmpty: true }).screen, 'none',
    'a saved "nothing yet" stays that way offline');
  assert.equal(describePartner(ok([1]), { hadAccess: true, cachedAt: 1, cachedEmpty: true }).screen, 'route',
    'a fresh answer wins over the saved one');
  const pm = describePartner({ status: 'network' }, { hadAccess: true, cachedAt: Date.UTC(2026, 10, 9, 20, 0), locale: 'en-CA' }).text;
  assert.doesNotMatch(pm, /\.\.$/, 'no double period after p.m.');
  assert.match(pm, /\.$/);
  assert.match(describePartner({ status: 'busy' }).text, /Too many tries/);
  assert.equal(describePartner({ status: 'server' }).text, "Couldn't load the route. Try again in a minute.");
});

/* ---------- the owner's list ---------- */

test('partnersCall lists, adds and removes with the session cookie, and no team code', async () => {
  const teams = [{ name: 'Archive', code: 'archive', build: 'latest', added: '2026-11-09T00:00:00.000Z', routes: ['awp-L', 'skills'], extra: 1 }, { name: 'Old', code: 'old', build: 'latest' }];
  const route_choices = [{ id: 'awp-L', name: 'AWP' }, { id: 'awp-R', name: 'AWP' }, { id: 'skills', name: 'Skills' }, { id: 'awp-L', name: 'dup' }, { id: '../x', name: 'bad' }];
  const f = fakeFetch(() => new Response(JSON.stringify({ ok: true, teams, route_choices })));
  const list = await partnersCall({ fetchFn: f });
  assert.equal(list.ok, true);
  assert.deepEqual(list.teams, [
    { name: 'Archive', code: 'archive', build: 'latest', added: '2026-11-09T00:00:00.000Z', routes: ['awp-L', 'skills'], needsNewPassword: false },
    { name: 'Old', code: 'old', build: 'latest', added: '', routes: DEFAULT_ROUTE_IDS, needsNewPassword: false },
  ]);
  assert.deepEqual(list.routeChoices, [{ id: 'awp-L', name: 'AWP' }, { id: 'awp-R', name: 'AWP' }, { id: 'skills', name: 'Skills' }]);
  await partnersCall({ method: 'POST', body: { name: 'Archive', code: 'archive', build: 'latest', routes: ['awp-L', 'skills'] }, fetchFn: f });
  await partnersCall({ method: 'DELETE', name: 'Iron Lions', fetchFn: f });
  assert.deepEqual(f.calls.map((c) => [c.init.method, c.url]), [
    ['GET', '/partners'], ['POST', '/partners'], ['DELETE', '/partners?name=Iron%20Lions'],
  ]);
  for (const c of f.calls) {
    assert.equal(c.init.credentials, 'same-origin');
    assert.equal('X-Team-Code' in c.init.headers, false);
  }
  assert.equal('X-Scourge-Client' in f.calls[0].init.headers, false, 'a read needs no client header');
  for (const c of f.calls.slice(1)) assert.match(c.init.headers['X-Scourge-Client'], /^web-uploader /);
  assert.equal(f.calls[1].init.headers['Content-Type'], 'application/json');
  assert.deepEqual(JSON.parse(f.calls[1].init.body), { name: 'Archive', code: 'archive', build: 'latest', routes: ['awp-L', 'skills'] });
});

test('cleanTeams: a team stored before routes existed can see the two match auton routes', () => {
  assert.deepEqual(cleanTeams([{ name: 'A', code: 'aaaa' }])[0].routes, ['awp-L', 'awp-R']);
  assert.deepEqual(cleanTeams([{ name: 'A', code: 'aaaa', routes: [] }])[0].routes, []);
  assert.deepEqual(cleanTeams([{ name: 'A', code: 'aaaa', routes: ['x', 'x', 5, '../y'] }])[0].routes, ['x']);
});

test('partnersCall turns refusals into sentences and flags an ended session', async () => {
  const answer = (status, body) => fakeFetch(() => new Response(JSON.stringify(body), { status }));
  const bad = await partnersCall({ method: 'POST', body: {}, fetchFn: answer(400, { ok: false, error: "password can't be the team code" }) });
  assert.equal(bad.message, "Password can't be the team code.");
  const gone = await partnersCall({ fetchFn: answer(401, { ok: false }) });
  assert.equal(gone.unauthorized, true);
  assert.match(gone.message, /signed out/);
  assert.equal((await partnersCall({ fetchFn: answer(429, {}) })).status, 429);
  const off = await partnersCall({ fetchFn: fakeFetch(() => { throw new TypeError('x'); }) });
  assert.match(off.message, /Couldn't reach/);
});

/* ---------- what the partner page loads ---------- */

const imports = (src) => [...src.matchAll(/^import[^'"]*['"]([^'"]+)['"]/gm)].map((m) => m[1]);

test('the partner page loads none of the uploader', () => {
  const html = read('partner.html');
  const scripts = [...html.matchAll(/<script[^>]*src=["']([^"']+)["']/g)].map((m) => m[1]);
  assert.deepEqual(scripts, ['partner.js']);
  assert.doesNotMatch(html, /app\.js|transport\.js|protocol\/|vendor\/|releases\.js|index\.html|manifest\.webmanifest|sw\.js/);
  // Every module it reaches, followed to the end.
  const seen = new Set();
  const walk = (name) => {
    if (seen.has(name)) return;
    seen.add(name);
    imports(read(name)).forEach((dep) => walk(dep.replace(/^\.\//, '')));
  };
  walk('partner.js');
  assert.deepEqual([...seen].sort(), ['mapdata.js', 'partner.js', 'partnerdata.js']);
});

test('the partner page asks the map for partner mode and checks it got it', () => {
  const js = read('partner.js');
  assert.match(js, /map\.html\?embed=1&partner=1/);
  assert.match(js, /api\.mode !== 'partner'/);
  assert.doesNotMatch(js, /X-Team-Code/);
});

function partnerOnly() {
  const html = read('map.html');
  const m = /function partnerOnly\(input\) \{[\s\S]*?\n {2}\}\n/.exec(html);
  assert.ok(m, 'map.html has partnerOnly');
  return new Function(`${m[0]}; return partnerOnly;`)();
}

test('map.html in partner mode reads only the match auton prediction', () => {
  const only = partnerOnly();
  const input = {
    mapData: { routes: [{ slot: 'A' }], sessions: [{ id: 'run-1' }] },
    csvTexts: [{ name: 'r.csv', text: 'SCOURGE,x' }],
    simulated: {
      schema: 1, tag: 'build-71-def5678', build: 71, generated: 'g', assumptions: 'private',
      routes: [{ id: 'awp-L' }, { id: 'awp-R' }, { id: 'skills', slot: 'skills' }, { id: 'recf', field: 'pinnacle' }, { id: 'taught-A-L', slot: 'A' }, { id: 'awp-L', slot: 'A' }],
    },
  };
  const out = only(input);
  assert.deepEqual(Object.keys(out), ['simulated']);
  assert.deepEqual(out.simulated.routes.map((r) => r.id), ['awp-L', 'awp-R']);
  assert.equal(out.simulated.assumptions, undefined);
  // The server decides which routes a team sees, so a plain route with another id is kept; a taught slot or a field tag is not.
  const more = only({ simulated: { routes: [{ id: 'solo-awp-L' }, { id: 'skills' }, { id: 'a b' }, { id: 'x', slot: 'A' }, { id: 'y', field: 'skills' }] } });
  assert.deepEqual(more.simulated.routes.map((r) => r.id), ['solo-awp-L', 'skills']);
  assert.deepEqual(only({}), { simulated: null });
  assert.deepEqual(only(null), { simulated: null });
});

test('map.html never offers drawing in partner mode', () => {
  const html = read('map.html');
  assert.match(html, /const canDraw = \(\) => !PARTNER && EMBED/);
  assert.match(html, /model = buildModel\(PARTNER \? partnerOnly\(input\) : input\)/);
  assert.match(html, /mode: PARTNER \? 'partner' : 'full'/);
});

test('the service worker keeps the share panel offline, never serves the partner page from its cache, and never caches the API', () => {
  const sw = read('sw.js');
  for (const f of ['./mapshare.js', './partnerdata.js', './net.js']) assert.ok(sw.includes(`'${f}'`), f);
  assert.ok(!/'\.\/partner\.(html|js)'/.test(sw));
  assert.match(sw, /searchParams\.get\('partner'\) === '1'/);
  assert.match(sw, /endsWith\('\/partner\.html'\)\) return fetch\(req\)/);
  const never = /const NEVER = (\[[^\]]*\]);/.exec(sw);
  assert.ok(never, 'sw.js lists the paths it never caches');
  const list = JSON.parse(never[1].replace(/'/g, '"'));
  for (const p of ['/builds', '/asset', '/map', '/session', '/login', '/partners', '/results', '/plans']) assert.ok(list.includes(p), p);
});

test('the partner picker is on the page, and the page no longer filters routes by id', () => {
  const html = read('partner.html');
  assert.match(html, /<select id="route-pick"/);
  const js = read('partner.js');
  assert.match(js, /groupRoutes/);
  assert.doesNotMatch(js, /awp-L|awp-R/);
});

test('the share panel sends the ticked routes, from route_choices', () => {
  const js = read('mapshare.js');
  assert.match(js, /body\.routes = ticked\(el\.routes\)/);
  assert.match(js, /body: \{ name: t\.name, code: t\.code, build: t\.build, routes \}/);
  assert.match(js, /r\.routeChoices/);
  assert.match(js, /partnerLink\(location\.origin\)/);
});

/* ---------- a partner whose stored password is too short ---------- */

test('cleanTeams carries the server\'s needs_new_password flag, and only a literal true counts', () => {
  const teams = cleanTeams([
    { name: 'A', code: 'abc', needs_new_password: true },
    { name: 'B', code: 'abcdefgh' },
    { name: 'C', code: 'abc', needs_new_password: 'yes' },
  ]);
  assert.deepEqual(teams.map((t) => t.needsNewPassword), [true, false, false]);
});

test('the relay\'s own error text is shown as sent, only capitalised and ended with a full stop', async () => {
  const f = fakeFetch(() => new Response(JSON.stringify({ ok: false, error: 'choose a different password' }), { status: 400 }));
  const r = await partnersCall({ method: 'POST', body: { name: 'A', code: 'x' }, fetchFn: f });
  assert.equal(r.message, 'Choose a different password.');
});

test('the share panel flags a team that needs a new password, offers to set one, and never re-sends the old code for a tick', async () => {
  const { NEW_PASSWORD_TEXT } = await import('../mapshare.js');
  assert.equal(NEW_PASSWORD_TEXT, 'This password no longer works. Set a new one of at least 8 characters.');
  const js = read('mapshare.js');
  assert.match(js, /t\.needsNewPassword\) \{[^}]*NEW_PASSWORD_TEXT/s, 'the line is on the team');
  assert.match(js, /'Set New Password'/);
  assert.match(js, /if \(t\.needsNewPassword\) \{ render\(\); startEdit\(t\); return; \}\n\s*const routes = ticked/, 'the route tick stops before it builds the request');
  assert.match(js, /if \(!t\.needsNewPassword\) meta\.append\('Password '/, 'the dead password is not shown');
});
