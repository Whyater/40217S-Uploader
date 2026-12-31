// The picker's rules on real releases: whose build shows, what Get Latest means, and what can't upload.
import { test, beforeEach } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import {
  slotModes, buildCatalog, olderList, buildTitle, newestFor, checkLatest, downloadLatest, downloadByTag, loadBuild, loadBuildByTag,
  loadPublished, loadFullBuilds, listStored, cleanupStored, getPicked, setPicked, storedTag, setKept, getRobot, setRobot,
  runSlotUploads, resultText, idleUploadText,
} from '../releases.js';
import { nothingPublished, unreachableText } from '../robots.js';

const cases = JSON.parse(readFileSync(new URL('./fixtures/robots.json', import.meta.url), 'utf8'));
const real = (n) => cases.find((c) => c.case === 'published release' && c.tag.startsWith(`build-${n}-`));
const enc = (s) => new TextEncoder().encode(s);
const sha = (u8) => createHash('sha256').update(u8).digest('hex');

function build(r, extra = ['auton-test-hot.package.bin']) {
  const files = {};
  for (const n of ['hot.package.bin', 'cold.package.bin', 'project.pros', ...extra]) files[n] = enc(n + r.tag);
  const sha256 = Object.fromEntries(Object.entries(files).map(([n, b]) => [n, sha(b)]));
  return { release: { tag: r.tag, title: r.title, notes: r.notes, built_at: r.published_at, sha256 }, files };
}
const FOUR = ['auton-test-hot.package.bin', 'drive-test-hot.package.bin', 'cascade-hot.package.bin'];
const b925 = build(real(925), FOUR);
const b437 = build(real(437), FOUR);
const c601 = build(real(601), []);
const [c874, c875, c877] = [874, 875, 877].map((n) => build(real(n)));
const supernovaRow = (n, sha7, at) => ({ tag: `supernova-build-${n}-${sha7}`, title: `Supernova (Build ${n})`, notes: `Built from ${sha7}: Supernova\n\nRobot: Supernova\nSlot 2: Supernova Practice\n\nx`, published_at: at });
const t12 = build(supernovaRow(12, 'abc1234', '2027-01-05T00:00:00Z'));
const t13 = build(supernovaRow(13, 'abc1235', '2027-01-06T00:00:00Z'));
const FULL = { version: 1, builds: [{ tag: b925.release.tag, note: 'RECF pts' }, { tag: b437.release.tag, note: 'Cascade' }] };

function makeCaches() {
  const stores = new Map();
  const make = (map) => ({
    async put(k, res) { map.set(String(k), new Uint8Array(await res.arrayBuffer())); },
    async match(k) { const v = map.get(String(k)); return v ? new Response(v) : undefined; },
  });
  return {
    async open(n) { if (!stores.has(n)) stores.set(n, new Map()); return make(stores.get(n)); },
    async has(n) { return stores.has(n); }, async delete(n) { return stores.delete(n); }, async keys() { return [...stores.keys()]; },
  };
}

// The team's server. label: what /builds calls each build's robot; swap answers one tag with another build's files.
function serve(builds, { latest = b925.release.tag, full = FULL, robots = true, lie = {} } = {}) {
  const asked = [];
  globalThis.fetch = async (url) => {
    asked.push(String(url));
    if (url === '/builds') {
      return Response.json({
        ok: true, latest, full_builds: full,
        releases: builds.map((b) => ({ tag: b.release.tag, name: b.release.title, published_at: b.release.built_at,
          ...(robots ? { robot: lie[b.release.tag] || cases.find((c) => c.tag === b.release.tag)?.robot || 'Supernova' } : {}) })),
      });
    }
    const q = new URL(url, 'https://x.example').searchParams;
    const b = builds.find((x) => x.release.tag === q.get('tag'));
    if (!b) return new Response('no', { status: 404 });
    if (q.get('name') === 'release.json') return Response.json(b.release);
    return b.files[q.get('name')] ? new Response(b.files[q.get('name')]) : new Response('no', { status: 404 });
  };
  return asked;
}
const EVERY = [b925, c874, c875, c877, c601, b437];

beforeEach(() => { globalThis.caches = makeCaches(); });

test('slots follow the robot', () => {
  const show = (b, r) => slotModes(b, r).map((m) => [m.slot, m.label, m.name, m.present]);
  assert.deepEqual(show(b925).map((r) => r.slice(0, 3)), [
    [1, 'Competition', 'Scourge'], [2, 'Auton Test', 'Scourge Auton Test'], [3, 'Drive Test', 'Scourge Drive Test'], [4, 'Cascade Only', 'Scourge Cascade']]);
  assert.deepEqual(show(c874), [[1, '', 'RED Chronos', true], [2, '', 'BLUE Chronos', true]]);
  assert.deepEqual(show(c875), [[1, '', 'Chronos FWD', true], [2, '', 'Chronos FWD 2', true]]);
  assert.deepEqual(show(c601), [[1, '', 'Chronos', true], [2, '', 'Chronos 2', false]]);
  assert.deepEqual(show(t12), [[1, 'Event', 'Supernova', true], [2, 'Practice', 'Supernova Practice', true]]);
  assert.deepEqual(show(build(supernovaRow(14, 'abc1236', '2027-01-07T00:00:00Z'), [])).map((r) => [r[0], r[3]]), [[1, true], [2, false]]);
  assert.equal(idleUploadText(t12, 'Supernova (Build 12)'), 'Ready to upload Supernova (Build 12) to slots 1 and 2.');
  // No build yet: what will go where.
  assert.deepEqual(show(null, 'Supernova').map((r) => r.slice(0, 3)), [[1, 'Event', 'Supernova'], [2, 'Practice', 'Supernova Practice']]);
  assert.deepEqual(show(null, 'Chronos').map((r) => r.slice(0, 3)), [[1, '', 'Chronos'], [2, '', 'Chronos 2']]);
  assert.equal(show(null).length, 4);
});

test('Get Latest: the Latest flag for Meteor, the newest full build else the last published one for the others', async () => {
  serve([t12, t13, ...EVERY]);
  const published = await loadPublished();
  const full = (await loadFullBuilds()).builds;
  const of = (robot, extra = {}) => newestFor(robot, { latest: b925.release.tag, published, fullBuilds: full, ...extra });
  assert.equal(of('Meteor'), b925.release.tag);
  assert.equal(of('Meteor', { latest: b437.release.tag }), b437.release.tag, 'the flag decides, as before');
  assert.equal(of('Chronos'), c874.release.tag, 'published after 875 and 877');
  assert.equal(of('Supernova'), t13.release.tag);
  assert.equal(of('Supernova', { fullBuilds: [...full, { tag: t12.release.tag, note: 'full' }] }), t12.release.tag, 'a full build beats a newer push');
  assert.equal(of('Supernova', { published: published.filter((p) => !p.tag.startsWith('supernova')) }), null);
  // Another robot's build marked Latest by mistake never reaches Meteor.
  assert.equal(of('Meteor', { latest: c874.release.tag }), b925.release.tag);
  assert.equal(of('Meteor', { latest: null }), null);
});

test('the build list, older list and names show only the picked robot', async () => {
  serve([t12, ...EVERY]);
  const published = await loadPublished();
  const fullBuilds = (await loadFullBuilds()).builds;
  const stored = EVERY.map((b) => b.release.tag);
  const kept = { [c877.release.tag]: 'First Chronos', [b437.release.tag]: 'Old one' };
  const cat = (robot) => buildCatalog({ robot, newestTag: newestFor(robot, { latest: b925.release.tag, published, fullBuilds }), fullBuilds, stored, kept })
    .map((g) => [g.id, g.items.map((i) => [i.title, i.label].filter(Boolean).join(' | '))]);
  assert.deepEqual(cat('Meteor'), [['newest', ['Build 925']], ['full', ['Old one (Build 437) | Cascade']]]);
  assert.deepEqual(cat('Chronos'), [['newest', ['RED Chronos (Build 874)']], ['kept', ['First Chronos (Build 877)']], ['device', ['Chronos FWD (Build 875)', 'Chronos (Build 601)']]]);
  assert.deepEqual(cat('Supernova'), [['newest', ['Supernova (Build 12)']]]);
  const older = (robot) => olderList({ robot, published, fullBuilds, stored, kept }).map((r) => r.title);
  assert.deepEqual(older('Chronos'), ['RED Chronos (Build 874)', 'Chronos FWD (Build 875)', 'First Chronos (Build 877)', 'Chronos (Build 601)']);
  assert.deepEqual(older('Meteor'), ['Build 925', 'Old one (Build 437)']);
  assert.equal(buildTitle(t12.release.tag, ''), 'Supernova (Build 12)');
});

test('a build of an old robot still stored here is on no list, and its robot is no pick', async () => {
  const f12 = build({ tag: 'fireball-build-12-abc1234', title: 'Fireball (Build 12)', notes: 'Built from abc1234: Fireball\n\nRobot: Fireball', published_at: '2026-12-26T00:00:00Z' });
  const keep = await caches.open(`scourge-bt-${f12.release.tag}`);
  const at = (n) => new URL(n, 'https://x.example/').href;
  for (const [n, b] of [...Object.entries(f12.files), ['release.json', JSON.stringify(f12.release)]]) for (const k of [n, `/${n}`, at(n)]) await keep.put(k, new Response(b));
  serve([f12, b925], { lie: { [f12.release.tag]: 'Fireball' } });
  await downloadLatest(null, 'Meteor');
  assert.deepEqual(await listStored(), [b925.release.tag]);
  for (const robot of ['Chronos', 'Supernova']) assert.equal(await loadBuild(robot), null, robot);
  assert.equal((await loadBuild('Meteor')).release.tag, b925.release.tag);
  assert.deepEqual((await loadPublished()).map((r) => r.tag), [b925.release.tag]);
  await setRobot('Fireball');
  assert.equal(await getRobot(), 'Meteor');
});

test('an older relay that names no robots: the release titles still sort them', async () => {
  serve([t12, ...EVERY], { robots: false });
  const published = await loadPublished();
  assert.equal(newestFor('Chronos', { latest: b925.release.tag, published, fullBuilds: null }), c874.release.tag);
  assert.equal(olderList({ robot: 'Meteor', published, fullBuilds: null }).length, 2);
});

test('checkLatest and downloadLatest follow the robot, and a robot with no builds is not an error', async () => {
  serve(EVERY);
  const r = await checkLatest('Chronos');
  assert.deepEqual([r.release.tag, r.isNew, r.offline], [c874.release.tag, true, false]);
  await downloadLatest(null, 'Chronos');
  assert.equal((await loadBuild('Chronos')).release.tag, c874.release.tag);
  assert.equal(await loadBuild('Meteor'), null);
  const none = await checkLatest('Supernova');
  assert.deepEqual([none.none, none.offline, none.isNew, none.release], [true, false, false, null]);
  await assert.rejects(downloadLatest(null, 'Supernova'), /No Supernova build is published yet/);
  // The relay could not read Supernova's place: that is not "none", and Meteor and Chronos don't notice.
  const real = globalThis.fetch;
  globalThis.fetch = async (url, options) => {
    const res = await real(url, options);
    return String(url).endsWith('/builds') ? Response.json({ ...(await res.json()), unreachable: ['Supernova'] }) : res;
  };
  const cut = await checkLatest('Supernova');
  assert.deepEqual([!!cut.none, cut.unreachable, cut.offline, cut.release], [false, true, false, null]);
  await assert.rejects(downloadLatest(null, 'Supernova'), /can't be reached right now/);
  await assert.rejects(loadPublished('Supernova'), /Supernova's builds can't be reached right now\. Try again later\./);
  assert.equal((await checkLatest('Chronos')).release.tag, c874.release.tag);
  assert.ok((await loadPublished('Chronos')).length > 0);
  assert.equal(unreachableText('Supernova', true), "Supernova's builds can't be reached right now. The one you have may not be the newest.");
  globalThis.fetch = real;
  globalThis.fetch = async () => { throw new TypeError('Failed to fetch'); };
  const off = await checkLatest('Supernova');
  assert.deepEqual([!!off.none, off.offline], [false, true]);
});

test('each robot keeps its own pick, and the Route Map always asks for the first robot', async () => {
  serve([t12, ...EVERY]);
  for (const b of [b925, b437, c875, c874, t12]) await downloadByTag(b.release.tag);
  await setPicked(b437.release.tag);
  await setPicked(c875.release.tag);
  assert.deepEqual([await getPicked('Meteor'), await getPicked('Chronos'), await getPicked('Supernova')], [b437, c875, t12].map((b) => b.release.tag));
  assert.equal((await loadBuild('Meteor')).release.tag, b437.release.tag);
  assert.equal((await loadBuild('Chronos')).release.tag, c875.release.tag);
  assert.equal((await loadBuild('Supernova')).release.tag, t12.release.tag);
  assert.equal(await storedTag(), b437.release.tag);
});

test('a phone whose old single pick was a Chronos build opens on its Meteor build', async () => {
  serve(EVERY);
  await downloadByTag(b925.release.tag);
  await downloadByTag(c877.release.tag);
  await downloadByTag(c874.release.tag);
  await (await caches.open('scourge-meta')).put('picked', new Response(c874.release.tag));
  assert.equal(await getRobot(), 'Meteor');
  assert.equal((await loadBuild('Meteor')).release.tag, b925.release.tag);
});

test('an old single pick that is a Chronos build becomes the Chronos pick', async () => {
  serve(EVERY);
  for (const b of [b925, c601, c874]) await downloadByTag(b.release.tag);
  await caches.delete('scourge-meta');
  await (await caches.open('scourge-meta')).put('picked', new Response(c601.release.tag));
  assert.equal((await loadBuild('Meteor')).release.tag, b925.release.tag);
  assert.equal(await getPicked('Chronos'), c601.release.tag);
  assert.equal((await loadBuild('Chronos')).release.tag, c601.release.tag);
  // A Chronos pick made since then is not overwritten by the old one.
  await setPicked(c874.release.tag);
  await loadBuild('Meteor');
  assert.equal(await getPicked('Chronos'), c874.release.tag);
});

test('newest goes by when a build was published, also after its own notes are read', async () => {
  const late = build(supernovaRow(20, 'abc1240', '2027-02-01T00:00:00Z'));
  const early = build(supernovaRow(21, 'abc1241', '2027-02-02T00:00:00Z'));
  serve([late, early], { full: null });
  const answer = globalThis.fetch;
  globalThis.fetch = async (url) => {
    if (url !== '/builds') return answer(url);
    const j = await (await answer(url)).json();
    j.releases.find((r) => r.tag === late.release.tag).published_at = '2027-02-03T00:00:00Z'; // built first, published last
    return Response.json(j);
  };
  assert.equal((await checkLatest('Supernova')).release.tag, late.release.tag);
  await downloadByTag(late.release.tag);
  assert.equal((await checkLatest('Supernova')).release.tag, late.release.tag);
});

test('with no pick saved, the newest stored Chronos build goes by when it was built', async () => {
  serve(EVERY);
  for (const b of [c877, c875, c874]) await downloadByTag(b.release.tag);
  await (await caches.open('scourge-meta')).put('picked-chronos', new Response('build-1-aaaaaaa'));
  assert.equal((await loadBuild('Chronos')).release.tag, c874.release.tag);
});

test('the picked robot is remembered; junk reads as Meteor', async () => {
  assert.equal(await getRobot(), 'Meteor');
  await setRobot('Supernova');
  assert.equal(await getRobot(), 'Supernova');
  await (await caches.open('scourge-meta')).put('robot', new Response('Nova'));
  assert.equal(await getRobot(), 'Meteor');
});

test('cleanup after one robot\'s download never touches another robot', async () => {
  const old = build({ tag: 'build-300-aaaaaaa', title: 'Build 300 (aaaaaaa)', notes: 'Built from aaaaaaa: Build 300', published_at: '2026-11-06T00:00:00Z' });
  serve([old, ...EVERY]);
  for (const b of [old, b437, c601, c877, c874, b925]) await downloadByTag(b.release.tag);
  await setKept(c877.release.tag, 'x');
  await loadFullBuilds();
  assert.deepEqual(await cleanupStored({ robot: 'Chronos', newestTag: c874.release.tag }), [], 'no Chronos full builds are listed, so nothing goes');
  assert.deepEqual(await cleanupStored({ robot: 'Meteor', newestTag: b925.release.tag }), ['build-300-aaaaaaa']);
  assert.equal((await listStored()).length, 5);
});

test('a build for another robot never starts uploading, even one that comes back from storage', async () => {
  serve(EVERY, { lie: { [c877.release.tag]: 'Meteor' } }); // the list calls it a Meteor build
  await loadPublished();
  await downloadByTag(c877.release.tag);
  const stored = await loadBuildByTag(c877.release.tag);
  const sent = [];
  const go = (robot) => runSlotUploads(stored, async (m) => { sent.push(m.name); }, { robot });
  await assert.rejects(go('Meteor'), /Build 877 is for Chronos, but Meteor is picked/);
  await assert.rejects(go('Supernova'), /is for Chronos, but Supernova is picked/);
  assert.deepEqual(sent, []);
  await go('Chronos');
  assert.deepEqual(sent, ['Chronos', 'Chronos 2']);
  // Reading its notes corrected the wrong list.
  assert.equal(await loadBuild('Meteor'), null);
  assert.equal((await loadBuild('Chronos')).release.tag, c877.release.tag);
  // And the wrong list, read again, does not undo that.
  assert.deepEqual(buildCatalog({ robot: 'Meteor', newestTag: c877.release.tag, fullBuilds: null }), []);
  const published = await loadPublished();
  assert.ok(!olderList({ robot: 'Meteor', published }).some((r) => r.tag === c877.release.tag));
});

test('Chronos wording never mentions slots 3 and 4', async () => {
  assert.equal(idleUploadText(c874, 'RED Chronos (Build 874)'), 'Ready to upload RED Chronos (Build 874) to slots 1 and 2.');
  const res = await runSlotUploads(c874, async () => {}, { robot: 'Chronos' });
  assert.equal(resultText('RED Chronos (Build 874)', res), 'Uploaded RED Chronos (Build 874) to slots 1 and 2. Run them from the brain screen.');
  const one = await runSlotUploads(c601, async () => {}, { robot: 'Chronos' });
  assert.equal(resultText('Chronos (Build 601)', one),
    'Uploaded Chronos (Build 601) to slot 1. Run it from the brain screen. Slot 2 skipped: this build has no slot 2 program, so slot 2 still has its old program.');
  const bad = await runSlotUploads(c874, async () => { throw new Error('No cable.'); }, { robot: 'Chronos' });
  assert.match(resultText('X', bad), /Slot 1 \(RED Chronos\) failed: No cable\./);
});

// app.js needs a page, so its own checkForNew is taken out of the file and given stand-ins.
test('the page: "can\'t be reached" goes away with the next check that finds otherwise, and an upload\'s line does not', async () => {
  const source = readFileSync(new URL('../app.js', import.meta.url), 'utf8');
  const from = source.indexOf('async function checkForNew(');
  const body = source.slice(from, source.indexOf('\n}\n', from) + 2);
  const S = { robot: 'Supernova', build: null, result: null };
  let answer;
  const nothing = () => {};
  const names = { S, checkLatest: async () => answer, unreachableText, nothingPublished, DEFAULT_ROBOT: 'Meteor', renderNet: nothing, render: nothing, log: nothing, tap: () => 'tap', downloadTag: nothing };
  const checkForNew = new Function(...Object.keys(names), `${body}; return checkForNew;`)(...Object.values(names));
  const away = { release: null, isNew: false, offline: false, unreachable: true };
  const check = async (a) => { answer = a; await checkForNew(); return S.result && S.result.text; };
  assert.equal(await check(away), "Supernova's builds can't be reached right now. Try again later.");
  assert.equal(S.none, false);
  assert.equal(await check({ release: null, isNew: false, offline: false, none: true }), null, 'it answers again, with nothing in it');
  S.build = { release: { tag: 'supernova-build-12-abc1234' } };
  assert.equal(await check(away), "Supernova's builds can't be reached right now. The one you have may not be the newest.");
  assert.equal(await check({ release: S.build.release, isNew: false, offline: false }), null, 'it answers again, and the newest is here');
  S.result = { kind: 'good', text: 'Uploaded.' };
  assert.equal(await check({ release: S.build.release, isNew: false, offline: false }), 'Uploaded.');
});
