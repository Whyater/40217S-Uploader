import { test, beforeEach } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import {
  MODES, validateName, checkLatest, downloadLatest, loadBuild, modeAvailable, storedTag, listStored, loadBuildByTag,
  slotModes, loadFullBuilds, cleanupStored, getPicked,
} from '../releases.js';

// Minimal in-memory Cache Storage.
function makeCaches() {
  const stores = new Map();
  const keyOf = (k) => String(k);
  const make = (map) => ({
    async put(k, res) { map.set(keyOf(k), new Uint8Array(await res.arrayBuffer())); },
    async match(k) { const v = map.get(keyOf(k)); return v ? new Response(v) : undefined; },
    async delete(k) { return map.delete(keyOf(k)); },
    async keys() { return [...map.keys()]; },
  });
  return {
    stores,
    async open(name) { if (!stores.has(name)) stores.set(name, new Map()); return make(stores.get(name)); },
    async has(name) { return stores.has(name); },
    async keys() { return [...stores.keys()]; },
    async delete(name) { return stores.delete(name); },
  };
}

const sha = (u8) => createHash('sha256').update(u8).digest('hex');
const enc = (s) => new TextEncoder().encode(s);

function makeRelease(tag, files) {
  const sha256 = {};
  for (const [n, b] of Object.entries(files)) sha256[n] = sha(b);
  return { tag, title: tag, notes: '', built_at: '2026-10-28T00:00:00Z', sha256 };
}

// The team's server: /builds lists the release, /asset?tag=..&name=.. serves its files. `tamper` swaps a
// file's bytes after the hash was computed. Every call must be a relative URL with the session cookie.
function serverFetch(release, files, { fullBuilds = null } = {}) {
  return async (url, init = {}) => {
    url = String(url);
    assert.ok(url.startsWith('/'), `relative URL only: ${url}`);
    assert.equal(init.credentials, 'same-origin', url);
    if (url === '/builds') return new Response(JSON.stringify({ ok: true, latest: release.tag, releases: [{ tag: release.tag, name: release.tag, published_at: '2026-10-28T00:00:00Z' }], full_builds: fullBuilds }));
    const m = /^\/asset\?tag=([^&]*)&name=(.*)$/.exec(url);
    if (!m) return new Response('nope', { status: 404 });
    const name = decodeURIComponent(m[2]);
    if (name === 'release.json') return new Response(JSON.stringify(release));
    if (files[name]) return new Response(files[name]);
    return new Response('nope', { status: 404 });
  };
}
function stubFetch(release, files, { offline = false, fullBuilds = null } = {}) {
  globalThis.fetch = offline
    ? async () => { throw new TypeError('Failed to fetch'); }
    : serverFetch(release, files, { fullBuilds });
}

const baseFiles = (tag) => ({
  'hot.package.bin': enc('hot-' + tag),
  'cold.package.bin': enc('cold-' + tag),
  'project.pros': enc('pros-' + tag),
});

async function activeTag() {
  const b = await loadBuild();
  return b && b.release.tag;
}

// Writes a complete build straight into a named cache.
async function seed(name, tag) {
  const files = baseFiles(tag);
  const cache = await globalThis.caches.open(name);
  for (const [n, b] of Object.entries(files)) await cache.put(n, new Response(b));
  await cache.put('release.json', new Response(JSON.stringify(makeRelease(tag, files))));
}

beforeEach(() => { globalThis.caches = makeCaches(); });

test('validateName accepts a normal name and trims', () => {
  assert.deepEqual(validateName('  Scourge  '), { ok: true, value: 'Scourge', message: '' });
});

test('validateName edge cases', () => {
  assert.equal(validateName('').ok, false);
  assert.equal(validateName('   ').ok, false);
  assert.equal(validateName('a'.repeat(20)).ok, true);
  assert.equal(validateName('a'.repeat(21)).ok, false);
  assert.equal(validateName(' Hello').value, 'Hello');
  assert.equal(validateName('_Hello').ok, false);
  assert.equal(validateName('-x').ok, false);
  assert.equal(validateName('Auton 2.1_a-b').ok, true);
  assert.equal(validateName('bad/name').ok, false);
  assert.equal(validateName(null).ok, false);
});

test('modeAvailable depends on the mode hot file', () => {
  const build = { release: {}, files: { 'hot.package.bin': new Uint8Array(1), 'cold.package.bin': new Uint8Array(1), 'project.pros': new Uint8Array(1) } };
  assert.equal(modeAvailable(build, 'competition'), true);
  assert.equal(modeAvailable(build, 'auton'), false);
  assert.equal(modeAvailable(build, 'nope'), false);
  assert.equal(modeAvailable(null, 'competition'), false);
  build.files['drive-test-hot.package.bin'] = new Uint8Array(1);
  assert.equal(modeAvailable(build, 'drive'), true);
  assert.equal(modeAvailable(build, 'cascade'), false);
  assert.equal(modeAvailable(build, 'autopath'), false);
  build.files['autopath-hot.package.bin'] = new Uint8Array(1);
  assert.equal(modeAvailable(build, 'autopath'), true);
  assert.equal(modeAvailable(build, 'cascade'), false);
  build.files['cascade-hot.package.bin'] = new Uint8Array(1);
  assert.equal(modeAvailable(build, 'cascade'), true);
  assert.equal(MODES.length, 4);
  assert.deepEqual(MODES.map((m) => m.slot), [1, 2, 3, 4]);
  assert.deepEqual(MODES.map((m) => m.name), ['Scourge', 'Scourge Auton Test', 'Scourge Drive Test', 'Scourge Cascade']);
});

test('checkLatest offline returns offline without throwing', async () => {
  stubFetch(null, {}, { offline: true });
  const r = await checkLatest();
  assert.equal(r.offline, true);
  assert.equal(r.isNew, false);
  assert.equal(r.release, null);
});

test('download stores a build, then checkLatest sees no update', async () => {
  const files = baseFiles('v1');
  const rel = makeRelease('v1', files);
  stubFetch(rel, files);
  const seen = [];
  await downloadLatest((p) => seen.push(p.done));
  assert.deepEqual(seen, [1, 2, 3]);
  const b = await loadBuild();
  assert.equal(b.release.tag, 'v1');
  assert.deepEqual(b.files['hot.package.bin'], files['hot.package.bin']);
  assert.equal((await checkLatest()).isNew, false);
  const rel2 = makeRelease('v2', baseFiles('v2'));
  stubFetch(rel2, baseFiles('v2'));
  const r = await checkLatest();
  assert.equal(r.isNew, true);
  assert.equal(r.release.tag, 'v2');
  assert.equal(r.offline, false);
});

test('first check with no stored build is new', async () => {
  const files = baseFiles('v1');
  stubFetch(makeRelease('v1', files), files);
  assert.equal((await checkLatest()).isNew, true);
  assert.equal(await loadBuild(), null);
});

test('hash mismatch leaves the old build untouched', async () => {
  const f1 = baseFiles('v1');
  stubFetch(makeRelease('v1', f1), f1);
  await downloadLatest();

  const f2 = baseFiles('v2');
  const rel2 = makeRelease('v2', f2);
  const served = { ...f2, 'cold.package.bin': enc('corrupted') };
  stubFetch(rel2, served);
  await assert.rejects(downloadLatest(), /Download was damaged \(cold\.package\.bin failed its SHA-256 check\)\./);

  const b = await loadBuild();
  assert.equal(b.release.tag, 'v1');
  assert.deepEqual(b.files['cold.package.bin'], f1['cold.package.bin']);
  assert.equal(await activeTag(), 'v1');
});

test('network failure mid-download leaves the old build untouched', async () => {
  const f1 = baseFiles('v1');
  stubFetch(makeRelease('v1', f1), f1);
  await downloadLatest();
  const f2 = baseFiles('v2');
  const served = { ...f2 };
  delete served['project.pros'];
  stubFetch(makeRelease('v2', f2), served);
  await assert.rejects(downloadLatest());
  assert.equal((await loadBuild()).release.tag, 'v1');
});

test('a newer download replaces the old build and drops stale files', async () => {
  const f1 = { ...baseFiles('v1'), 'auton-test-hot.package.bin': enc('a1') };
  stubFetch(makeRelease('v1', f1), f1);
  await downloadLatest();
  assert.equal(modeAvailable(await loadBuild(), 'auton'), true);
  const f2 = baseFiles('v2');
  stubFetch(makeRelease('v2', f2), f2);
  await downloadLatest();
  const b = await loadBuild();
  assert.equal(b.release.tag, 'v2');
  assert.equal(modeAvailable(b, 'auton'), false);
  assert.equal(modeAvailable(b, 'competition'), true);
});

test('interrupted swap before the pointer flip keeps the old build', async () => {
  const f1 = baseFiles('v1');
  stubFetch(makeRelease('v1', f1), f1);
  await downloadLatest();
  const f2 = baseFiles('v2');
  stubFetch(makeRelease('v2', f2), f2);
  // Simulate the tab dying after the temp cache is written, at the pointer write.
  const real = globalThis.caches.open.bind(globalThis.caches);
  globalThis.caches.open = async (name) => {
    const c = await real(name);
    if (name !== 'scourge-meta') return c;
    return { ...c, put: async () => { throw new Error('tab died'); } };
  };
  await assert.rejects(downloadLatest(), /Couldn't save the download/);
  globalThis.caches.open = real;
  const b = await loadBuild();
  assert.equal(b.release.tag, 'v1');
  assert.deepEqual(b.files['hot.package.bin'], f1['hot.package.bin']);
});

test('a half-written build cache (files but no release.json) is not a build', async () => {
  const f1 = baseFiles('v1');
  stubFetch(makeRelease('v1', f1), f1);
  await downloadLatest();
  // What a tab killed in the middle of writing v2 leaves behind: files, no release.json yet.
  const c = await globalThis.caches.open('scourge-bt-v2');
  await c.put('hot.package.bin', new Response(enc('hot-v2')));
  assert.equal(await activeTag(), 'v1');
  assert.deepEqual(await listStored(), ['v1']);
  assert.equal(await loadBuildByTag('v2'), null);
});

test('picking the new build is the last write, and the old one stays stored', async () => {
  const f1 = baseFiles('v1');
  stubFetch(makeRelease('v1', f1), f1);
  await downloadLatest();
  const f2 = baseFiles('v2');
  stubFetch(makeRelease('v2', f2), f2);
  await downloadLatest();
  assert.equal(await activeTag(), 'v2');
  // No full-builds list was ever fetched, so cleanup is not allowed to delete v1.
  assert.deepEqual((await listStored()).sort(), ['v1', 'v2']);
});

test('legacy cache is read when there is no pointer, then replaced by a download', async () => {
  await seed('scourge-build-v1', 'old');
  assert.equal(await activeTag(), 'old');
  const f2 = baseFiles('v2');
  stubFetch(makeRelease('v2', f2), f2);
  await downloadLatest();
  assert.equal(await activeTag(), 'v2');
  assert.equal(globalThis.caches.stores.has('scourge-build-v1'), false);
  // The old build moved into the library instead of being lost.
  assert.deepEqual((await listStored()).sort(), ['old', 'v2']);
  const old = await loadBuildByTag('old');
  assert.deepEqual(old.files['hot.package.bin'], baseFiles('old')['hot.package.bin']);
});

test('an old-layout phone (A/B caches and pointer) loads offline, then migrates and keeps the build', async () => {
  const oldTag = 'build-414-aaaaaaa';
  const oldFiles = { ...baseFiles(oldTag), 'cascade-hot.package.bin': enc('x' + oldTag) };
  const cache = await globalThis.caches.open('scourge-build-b');
  for (const [n, b] of Object.entries(oldFiles)) await cache.put(n, new Response(b));
  await cache.put('release.json', new Response(JSON.stringify(makeRelease(oldTag, oldFiles))));
  const p = await globalThis.caches.open('scourge-build-pointer');
  await p.put('active', new Response('scourge-build-b'));

  // Offline: the old build is still the upload source, with all four slots it had.
  stubFetch(null, {}, { offline: true });
  const b = await loadBuild();
  assert.equal(b.release.tag, oldTag);
  assert.deepEqual(slotModes(b).map((m) => m.present), [true, false, false, true]);
  assert.deepEqual(await listStored(), [oldTag]);
  assert.equal(await storedTag(), oldTag);

  // Online: an empty full-builds list is refused, the newest downloads, and the old build survives cleanup.
  const newTag = 'build-437-bbbbbbb';
  const f2 = baseFiles(newTag);
  const rel2 = makeRelease(newTag, f2);
  stubFetch(rel2, f2, { fullBuilds: { version: 1, builds: [] } });
  assert.equal((await loadFullBuilds()).builds, null);
  await downloadLatest();
  assert.equal(await getPicked(), newTag);
  for (const n of ['scourge-build-a', 'scourge-build-b', 'scourge-build-pointer']) assert.equal(globalThis.caches.stores.has(n), false);
  assert.deepEqual(await cleanupStored({ newestTag: newTag }), []);
  assert.deepEqual((await listStored()).sort(), [oldTag, newTag]);
  assert.deepEqual((await loadBuildByTag(oldTag)).files['cascade-hot.package.bin'], oldFiles['cascade-hot.package.bin']);

  // And offline again, both are still there.
  stubFetch(null, {}, { offline: true });
  assert.equal((await loadBuild()).release.tag, newTag);
  assert.ok(await loadBuildByTag(oldTag));
});

test('an incomplete active cache falls back to the other valid one', async () => {
  await seed('scourge-build-b', 'good');
  const a = await globalThis.caches.open('scourge-build-a');
  await a.put('release.json', new Response(JSON.stringify(makeRelease('bad', baseFiles('bad')))));
  const p = await globalThis.caches.open('scourge-build-pointer');
  await p.put('active', new Response('scourge-build-a'));
  assert.equal(await activeTag(), 'good');
});

test('a build missing a listed file is not valid', async () => {
  await seed('scourge-build-v1', 'old');
  const c = await globalThis.caches.open('scourge-build-v1');
  await c.delete('cold.package.bin');
  assert.equal(await loadBuild(), null);
});

test('captive portal HTML gives a plain message', async () => {
  globalThis.fetch = async () => new Response('<html>Sign in to Wi-Fi</html>');
  await assert.rejects(downloadLatest(), /^Error: Couldn't read the release info\. If you're on public Wi-Fi/);
  const r = await checkLatest();
  assert.equal(r.offline, true);
  assert.equal(r.isNew, false);
  assert.match(r.error, /public Wi-Fi/);
});

test('storedTag reads the tag without loading the files', async () => {
  assert.equal(await storedTag(), null);
  await seed('scourge-build-v1', 'old');
  assert.equal(await storedTag(), 'old');
  await seed('scourge-build-b', 'new');
  const p = await globalThis.caches.open('scourge-build-pointer');
  await p.put('active', new Response('scourge-build-b'));
  assert.equal(await storedTag(), 'new');
});

test('a build with a program name shows it and uploads slot 1 under it', async () => {
  const { programName, rememberProgram, buildTitle, slotModes } = await import('../releases.js');
  const mk = (tag, notes, shaMap) => ({ release: { tag, notes, sha256: shaMap }, files: {} });
  // Scourge builds: no name, nothing changes.
  assert.equal(programName('Built from 427398c: Build 600'), null);
  assert.equal(programName('built from 427398c: build 600'), null);
  assert.equal(programName('Built from robot code commit 427398c'), null);
  assert.equal(programName(''), null);
  assert.equal(programName('Built from abc1234: <script>'), null);
  assert.equal(programName('Built from abc1234: ' + 'x'.repeat(21)), null);
  rememberProgram('build-600-bc9a0b3', 'Built from bc9a0b3: Build 600');
  assert.equal(buildTitle('build-600-bc9a0b3', ''), 'Build 600');
  assert.equal(slotModes(mk('build-600-bc9a0b3', 'Built from bc9a0b3: Build 600'))[0].name, 'Scourge');
  // Chronos.
  assert.equal(programName('Built from 427398c: Chronos\nmore'), 'Chronos');
  rememberProgram('build-601-427398c', 'Built from 427398c: Chronos');
  assert.equal(buildTitle('build-601-427398c', ''), 'Chronos (Build 601)');
  assert.equal(buildTitle('build-601-427398c', 'Mine'), 'Mine (Build 601)');
  const modes = slotModes(mk('build-601-427398c', 'Built from 427398c: Chronos'));
  assert.equal(modes[0].name, 'Chronos');
  assert.equal(modes[1].name, 'Chronos 2');
});

test('a Slot 2 line in the notes body names slot 2 only for builds with a program name', async () => {
  const { slot2Name, slotModes } = await import('../releases.js');
  const mk = (tag, notes) => ({ release: { tag, notes, sha256: {} }, files: {} });
  const ex = 'Built from abc1234: RED Chronos\n\nSlot 2: BLUE Chronos\nother text';
  assert.equal(slot2Name(ex), 'BLUE Chronos');
  assert.equal(slot2Name(ex.replace(/\n/g, '\r\n')), 'BLUE Chronos');
  const modes = slotModes(mk('build-602-abc1234', ex));
  assert.equal(modes[0].name, 'RED Chronos');
  assert.equal(modes[1].name, 'BLUE Chronos');
  // No line: slot 1's name with a 2, so nothing on Chronos is called Scourge.
  assert.equal(slot2Name('Built from abc1234: RED Chronos'), null);
  assert.equal(slotModes(mk('build-602-abc1234', 'Built from abc1234: RED Chronos'))[1].name, 'RED Chronos 2');
  // Scourge subject: default.
  const sc = 'Built from abc1234: Build 878\n\nSlot 2: X';
  assert.equal(slot2Name(sc), null);
  assert.equal(slotModes(mk('build-878-abc1234', sc))[1].name, 'Scourge Auton Test');
  // Junk names, and the subject line itself, are ignored.
  assert.equal(slot2Name('Built from abc1234: RED Chronos\nSlot 2: <script>'), null);
  assert.equal(slot2Name('Built from abc1234: RED Chronos\nSlot 2: Build 5'), null);
  assert.equal(slot2Name('Built from abc1234: RED Chronos\nSlot 2: ' + 'x'.repeat(21)), null);
  assert.equal(slot2Name(''), null);
  assert.equal(slot2Name(null), null);
});
