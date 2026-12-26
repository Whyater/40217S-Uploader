// Release data for the web uploader: the builds stored on this device, which
// one is picked, what is published, and downloads that are verified before
// they replace anything.

import { apiInit, goToLogin, SIGNED_OUT } from './net.js';
import { BRAIN_CHECK, DEFAULT_ROBOT, brainAgain, brainMoved, brainOwner, brainQuestion, isBuildTag, knownRobot, listedRobot, notUploaded, unreachableText, uploadStop } from './robots.js';

export const MODES = [
  { id: 'competition', label: 'Competition', slot: 1, name: 'Scourge', hot: 'hot.package.bin' },
  { id: 'auton', label: 'Auton Test', slot: 2, name: 'Scourge Auton Test', hot: 'auton-test-hot.package.bin' },
  { id: 'drive', label: 'Drive Test', slot: 3, name: 'Scourge Drive Test', hot: 'drive-test-hot.package.bin' },
  { id: 'cascade', label: 'Cascade Only', slot: 4, name: 'Scourge Cascade', hot: 'cascade-hot.package.bin' },
];

// Older releases shipped a real Auto Pathing program in slot 4.
export const LEGACY_SLOT4 = { id: 'autopath', label: 'Auto Pathing', slot: 4, name: 'Scourge Auto Pathing', hot: 'autopath-hot.package.bin' };

// The other robots' slots. Slot 2 is the same file for every robot. Chronos never had names for its slots, only
// for its programs, so its labels are empty. Fireball's slot 8 is its measuring program, slot 3 its first drives.
const OTHER_SLOTS = {
  Chronos: [{ ...MODES[0], label: '', name: 'Chronos' }, { ...MODES[1], label: '', name: 'Chronos 2' }],
  Fireball: [{ ...MODES[0], name: 'Fireball' }, { ...MODES[1], label: 'Skills', name: 'Fireball Skills' },
    { id: 'first-steps', label: 'First Steps', slot: 3, name: 'Fireball First Steps', hot: 'first-steps-hot.package.bin' },
    { id: 'first-day', label: 'First Day', slot: 8, name: 'Fireball First Day', hot: 'first-day-hot.package.bin' }],
};

const REQUIRED = ['hot.package.bin', 'cold.package.bin', 'project.pros'];

export const NAME_RE = /^[A-Za-z0-9][A-Za-z0-9 _.\-]{0,19}$/;

export function validateName(s) {
  const value = String(s == null ? '' : s).trim();
  if (value.length === 0) return { ok: false, value, message: 'Enter a program name.' };
  if (value.length > 20) return { ok: false, value, message: 'Use 20 characters or fewer.' };
  if (!NAME_RE.test(value)) {
    return { ok: false, value, message: 'Start with a letter or number. Use only letters, numbers, spaces, dots, dashes, and underscores.' };
  }
  return { ok: true, value, message: '' };
}

/* ---------- slot 4 and the slot list ---------- */

function listedFiles(build) {
  if (!build) return [];
  const sha = build.release && build.release.sha256;
  if (sha && typeof sha === 'object' && Object.keys(sha).length) return Object.keys(sha);
  return Object.keys(build.files || {});
}

// Build 437 put Cascade Only in slot 4 but still shipped it as autopath-hot.package.bin.
const CASCADE_IN_AUTOPATH_FROM = 437;

// Cascade Only if the release lists it, else the autopath file (Cascade Only
// from Build 437 on, Auto Pathing before), else the build has no slot 4 (the
// Cascade Only entry, marked absent).
export function slot4Mode(build) {
  const names = listedFiles(build);
  if (names.includes(MODES[3].hot)) return MODES[3];
  if (names.includes(LEGACY_SLOT4.hot)) {
    const n = buildNumber(build && build.release && build.release.tag);
    return n != null && n >= CASCADE_IN_AUTOPATH_FROM ? { ...MODES[3], hot: LEGACY_SLOT4.hot } : LEGACY_SLOT4;
  }
  return MODES[3];
}

export function modeById(build, modeId) {
  if (modeId === LEGACY_SLOT4.id) return LEGACY_SLOT4;
  if (modeId === MODES[3].id) {
    const m = slot4Mode(build);
    return m.id === modeId ? m : MODES[3];
  }
  return [...MODES, ...OTHER_SLOTS.Fireball].find((m) => m.id === modeId) || null;
}

export function modeAvailable(build, modeId) {
  if (!build || !build.files) return false;
  const mode = modeById(build, modeId);
  if (!mode) return false;
  return !!build.files[mode.hot] && !!build.files['cold.package.bin'] && !!build.files['project.pros'];
}

// The slots a build would fill, in slot order: 1 to 4 for Meteor, 1 and 2 for Chronos, 1, 2, 3 and 8 for Fireball.
// present: false means the build has no program for that slot. With no build, `robot` says whose slots to list.
export function slotModes(build, robot = build ? listedRobot(build.release) : DEFAULT_ROBOT) {
  // A build with its own program name (Chronos) puts that name on slot 1.
  const notes = build && build.release && build.release.notes;
  const [one, two, ...rest] = OTHER_SLOTS[robot] || MODES;
  const own = programName(notes);
  const first = own ? { ...one, name: own } : one;
  const s2 = slot2Name(notes);
  const second = { ...two };
  if (s2) second.name = s2;
  // No name of its own: slot 1's, numbered, so a Chronos program is never called Scourge on the brain.
  else if (robot === 'Chronos' && own) second.name = `${own.slice(0, 18).trim()} 2`;
  const modes = OTHER_SLOTS[robot] ? [first, second, ...rest] : [first, second, MODES[2], slot4Mode(build)];
  return modes.map((m) => ({ ...m, present: !!build && modeAvailable(build, m.id) }));
}

/* ---------- build names and catalog (pure) ---------- */

export function buildNumber(tag) {
  const m = /^(?:[a-z]+-)?build-(\d+)(?=-|$)/.exec(String(tag || ''));
  return m ? Number(m[1]) : null;
}

export function shortTag(tag) {
  const n = buildNumber(tag);
  return n == null ? String(tag || '') : `Build ${n}`;
}

// The program name in release notes ("Built from 427398c: Chronos" gives
// "Chronos"). Scourge builds say "Build 600" there, so they have no name and
// everything stays as it was. Anything that isn't a plain short name is ignored.
const PROGRAM_NAME_RE = /^[A-Za-z0-9][A-Za-z0-9 _-]{0,19}$/;
export function programName(notes) {
  const first = String(notes == null ? '' : notes).split('\n')[0].trim();
  const m = /^Built from [0-9a-fA-F]+:\s*(.*)$/.exec(first);
  if (!m) return null;
  const name = m[1].trim();
  if (/^Build \d+$/i.test(name) || !PROGRAM_NAME_RE.test(name)) return null;
  return name;
}

// Slot 2's brain name: a notes body line of exactly "Slot 2: <name>" ("Slot 2: BLUE Chronos").
// It counts only when the build also has a slot 1 program name (so Scourge builds never change)
// and the name is a plain short one.
export function slot2Name(notes) {
  if (!programName(notes)) return null;
  const lines = String(notes).split('\n');
  for (let i = 1; i < lines.length; i++) {
    const m = /^Slot 2:\s*(.*)$/.exec(lines[i].trim());
    if (!m) continue;
    const name = m[1].trim();
    if (/^Build \d+$/i.test(name) || !PROGRAM_NAME_RE.test(name)) return null;
    return name;
  }
  return null;
}

// What is known about builds by tag, filled whenever a release's notes (or the published list) are read, so
// lists can show "Chronos (Build 601)" and the right robot for builds that are not loaded.
const PROGRAM_NAMES = new Map();
const LISTED = new Map(); // tag -> robot
const READ = new Set(); // tags whose robot came from the build's own notes, which beat the list
const TIMES = new Map(); // tag -> when it was published, or built while the list has not been read
const PUBLISHED = new Set(); // tags whose time is the published one
export function rememberProgram(tag, notes) {
  if (typeof tag !== 'string' || !tag) return;
  const name = programName(notes);
  if (name) PROGRAM_NAMES.set(tag, name);
}
function rememberRelease(rel) {
  if (!rel || typeof rel.tag !== 'string' || !rel.tag) return;
  rememberProgram(rel.tag, rel.notes);
  LISTED.set(rel.tag, listedRobot(rel));
  READ.add(rel.tag);
  if (typeof rel.built_at === 'string' && !PUBLISHED.has(rel.tag)) TIMES.set(rel.tag, rel.built_at);
}
// One row of the server's list: no notes, but a name like "RED Chronos (Build 874)" and usually the robot.
function rememberListed(row) {
  if (!READ.has(row.tag)) LISTED.set(row.tag, knownRobot(row.robot) || listedRobot({ tag: row.tag, title: row.name }));
  if (typeof row.published_at === 'string') { TIMES.set(row.tag, row.published_at); PUBLISHED.add(row.tag); }
  const m = /^(.*\S)\s*\(Build \d+\)$/.exec(typeof row.name === 'string' ? row.name : '');
  if (m && PROGRAM_NAME_RE.test(m[1]) && !PROGRAM_NAMES.has(row.tag)) PROGRAM_NAMES.set(row.tag, m[1]);
}
// Whose list a tag shows in. Only for lists: an upload is decided by the build's own notes (uploadStop).
export const robotByTag = (tag) => LISTED.get(tag) || listedRobot({ tag });

const byNumberDesc = (a, b) => (buildNumber(b.tag) ?? -1) - (buildNumber(a.tag) ?? -1);
// Meteor's numbers only go up. Chronos 874 was built after 875 and 877, so the other robots go by time first.
const timeOf = (tag) => Date.parse(TIMES.get(tag) || '') || 0;
const newestFirst = (robot) => (robot === DEFAULT_ROBOT ? byNumberDesc : (a, b) => timeOf(b.tag) - timeOf(a.tag) || byNumberDesc(a, b));
const ofRobot = (list, robot) => list.filter((x) => robotByTag(x.tag) === robot);

/**
 * The build Get Latest gets. Meteor: the one the server lists as Latest. The others: their newest full build, else
 * their last published build. They never go by the Latest flag, which installed older uploaders take as theirs.
 */
export function newestFor(robot, { latest, published, fullBuilds }) {
  const rows = (published || []).filter((p) => robotByTag(p.tag) === robot).sort(newestFirst(robot));
  if (robot === DEFAULT_ROBOT) {
    if (!latest) return null;
    return robotByTag(latest) === robot ? latest : (rows[0] || {}).tag || null;
  }
  const fulls = ofRobot(fullBuilds || [], robot).sort(newestFirst(robot));
  return ((fulls[0] || rows[0]) || {}).tag || null;
}

export function validateKeepName(s) {
  const raw = String(s == null ? '' : s);
  if (/[\r\n]/.test(raw)) return { ok: false, value: raw.trim(), message: 'Use a single line.' };
  const value = raw.trim();
  if (value.length === 0) return { ok: false, value, message: 'Enter a name.' };
  if (value.length > 40) return { ok: false, value, message: 'Use 40 characters or fewer.' };
  return { ok: true, value, message: '' };
}

// "Skills backup (Build 437)" for a kept build, "Build 437" otherwise.
export function buildTitle(tag, keptName) {
  const base = shortTag(tag);
  if (keptName) return `${keptName} (${base})`;
  const own = PROGRAM_NAMES.get(tag);
  return own && base !== String(tag || '') ? `${own} (${base})` : base;
}

// The 3 highest-numbered entries of full-builds.json except the newest build.
const FULL_SHOWN = 3;
// Cleanup keeps this many of the newest full builds.
const FULL_KEPT = 3;

/**
 * Groups for the build picker, in order: Newest, Full Builds, Kept, Also on This Device.
 * fullBuilds: [{tag, note}] or null when unknown. kept: {tag: name} or null.
 * A build shows once, in the first group that claims it. Only the picked robot's builds show.
 */
export function buildCatalog({ robot = DEFAULT_ROBOT, newestTag, fullBuilds, stored = [], kept = null }) {
  const keptMap = kept || {};
  const mine = (t) => robotByTag(t) === robot;
  const order = newestFirst(robot);
  const storedSet = new Set(stored.filter(mine));
  const fullList = ofRobot(fullBuilds || [], robot);
  const fullKnown = Array.isArray(fullBuilds) && (robot === DEFAULT_ROBOT || fullList.length > 0);
  const fullByTag = new Map(fullList.map((f) => [f.tag, f]));
  const shown = new Set();
  const make = (tag, label) => ({
    tag, label: label || '', stored: storedSet.has(tag), kept: Object.prototype.hasOwnProperty.call(keptMap, tag),
    title: buildTitle(tag, keptMap[tag]),
  });
  const groups = [];
  const add = (id, title, items) => { if (items.length) groups.push({ id, title, items }); items.forEach((i) => shown.add(i.tag)); };

  if (newestTag && mine(newestTag)) {
    add('newest', 'Newest', [make(newestTag, fullKnown && !fullByTag.has(newestTag) ? 'test build' : '')]);
  }
  const fulls = fullList.filter((f) => f.tag !== newestTag).sort(order).slice(0, FULL_SHOWN);
  add('full', 'Full Builds', fulls.map((f) => make(f.tag, f.note || 'full build')));
  const keptTags = Object.keys(keptMap).filter((t) => mine(t) && !shown.has(t)).sort((a, b) => order({ tag: a }, { tag: b }));
  add('kept', 'Kept', keptTags.map((t) => make(t, '')));
  const others = [...storedSet].filter((t) => !shown.has(t)).sort((a, b) => order({ tag: a }, { tag: b }));
  add('device', 'Also on This Device', others.map((t) => make(t, '')));
  return groups;
}

// The picked robot's published builds, newest first, for the Older Build list.
export function olderList({ robot = DEFAULT_ROBOT, published, fullBuilds, stored = [], kept = null }) {
  const noteOf = new Map((Array.isArray(fullBuilds) ? fullBuilds : []).map((f) => [f.tag, f.note || 'full build']));
  const storedSet = new Set(stored);
  const keptMap = kept || {};
  return ofRobot(published || [], robot).map((p) => ({
    tag: p.tag, date: p.date || '', title: buildTitle(p.tag, keptMap[p.tag]),
    note: noteOf.get(p.tag) || '', stored: storedSet.has(p.tag),
  }));
}

/**
 * Tags to delete after a good download. Keeps the newest, the 3 newest full
 * builds, every kept build and the picked build. Deletes nothing while the
 * newest build, the full-builds list or the kept list is unknown. Only `robot`'s builds can go, and none while
 * the list names no full build of a robot other than Meteor.
 */
export function cleanupPlan({ robot = DEFAULT_ROBOT, stored, newestTag, fullBuilds, kept, picked }) {
  if (!newestTag || !Array.isArray(fullBuilds) || !kept || typeof kept !== 'object') return [];
  const fulls = ofRobot(fullBuilds, robot);
  if (robot !== DEFAULT_ROBOT && !fulls.length) return [];
  const keep = new Set([newestTag, ...Object.keys(kept)]);
  if (picked) keep.add(picked);
  fulls.sort(newestFirst(robot)).slice(0, FULL_KEPT).forEach((f) => keep.add(f.tag));
  return stored.filter((t) => robotByTag(t) === robot && !keep.has(t));
}

/* ---------- multi-slot upload (pure sequencing) ---------- */

export function slotList(slots) {
  const s = slots.map(String);
  const word = s.length === 1 ? 'slot' : 'slots';
  if (s.length <= 1) return `${word} ${s.join('')}`;
  if (s.length === 2) return `${word} ${s[0]} and ${s[1]}`;
  return `${word} ${s.slice(0, -1).join(', ')}, and ${s[s.length - 1]}`;
}

export const progressText = (label, i, n, mode) =>
  `Uploading ${label}, ${i} of ${n}: ${mode.name} (slot ${mode.slot})\u2026 Keep the cable plugged in.`;

export const skippedText = (mode) =>
  `Slot ${mode.slot} skipped: this build has no ${mode.label ? `${mode.label} version` : `slot ${mode.slot} program`}, so slot ${mode.slot} still has its old program.`;

export function idleUploadText(build, label) {
  const slots = slotModes(build).filter((m) => m.present).map((m) => m.slot);
  return `Ready to upload ${label} to ${slotList(slots)}.`;
}

// PROS deletes every program that used the old library. A slot erased and then
// uploaded again later in the same run is fine; one that was not is lost.
export function lostText(lost) {
  const many = lost.length > 1;
  return `The new code replaced the PROS library, so the brain deleted ${many ? `the programs in slots ${lost.join(' and ')}` : `the program in slot ${lost[0]}`}. Upload ${many ? 'those modes' : 'that mode'} again if you need ${many ? 'them' : 'it'}.`;
}

export function erasedSlots(files) {
  return [...new Set((files || []).map((f) => Number((/^slot_(\d+)\.bin$/.exec(f) || [])[1])))].filter((n) => n);
}

/**
 * Looks at the Brain before anything is sent to it. True means go on.
 * readPrograms() gives [{ slot, name }] and may fail; ask(question) shows the question and gives true for "go on".
 * After a yes it looks once more: the cable may have been moved while the question was up.
 * Returns { go, why, was }: why is the line to show when nothing was sent, was is whose Brain it is, for checkBrainAgain.
 */
export async function checkBrain(robot, readPrograms, ask) {
  if (!BRAIN_CHECK[robot]) return { go: true, why: '', was: null };
  const { question } = await lookAtBrain(robot, readPrograms);
  const was = brainOwner(question, robot);
  if (!question) return { go: true, why: '', was };
  if ((await ask(question)) !== true) return { go: false, why: notUploaded(question, robot), was };
  return checkBrainAgain(robot, was, readPrograms, ask);
}

async function lookAtBrain(robot, readPrograms) {
  let programs = null;
  let part = [];
  try { programs = await readPrograms(); } catch (e) { part = (e && e.programs) || []; /* not read: the question says so */ }
  return { programs: programs || part, question: brainQuestion(programs, robot, part) };
}

/**
 * Is it still the same Brain? was: from checkBrain or the last checkBrainAgain. wrote, done, left: see brainAgain and
 * brainMoved. One to ask about is read once more first. Returns what checkBrain returns.
 */
export async function checkBrainAgain(robot, was, readPrograms, ask, { wrote = null, done = [], left = [] } = {}) {
  if (!BRAIN_CHECK[robot]) return { go: true, why: '', was };
  for (let tries = 1; ; tries++) {
    const { programs, question } = await lookAtBrain(robot, readPrograms);
    const then = brainAgain(was, question, robot, programs, wrote);
    // Once the picked robot's Brain was seen, an earlier yes to another one no longer counts.
    if (then === 'go') return { go: true, why: '', was: question ? was : robot };
    if (then === 'ask' && tries === 1) continue;
    if (then === 'stop' || (await ask(question)) !== true) return { go: false, why: brainMoved(question, robot, done, left), was };
    was = 'unread';
  }
}

/**
 * Upload every program the build has, in slot order, stopping at the first
 * failure. uploadOne(mode, { erased(files) }) does one slot.
 * Returns { done, failed, notUploaded, skipped, lost }.
 * before({ wrote, done, left }) runs ahead of every slot but the first; a text it returns stops the run there, as `stopped`.
 * With `robot` (the picked one), a build for any other robot is refused before anything is sent.
 */
export async function runSlotUploads(build, uploadOne, { onStart, robot, before } = {}) {
  const stop = robot === undefined ? '' : uploadStop(build && build.release, robot);
  if (stop) throw new Error(stop);
  const plan = slotModes(build);
  const todo = plan.filter((m) => m.present);
  const skipped = plan.filter((m) => !m.present);
  const done = [];
  let failed = null;
  let stopped = '';
  const alive = new Set();
  const everErased = new Set();
  let current = null;
  const ctx = {
    erased(files) {
      for (const n of erasedSlots(files)) { everErased.add(n); alive.delete(n); }
    },
  };
  for (let i = 0; i < todo.length; i++) {
    const mode = todo[i];
    current = mode;
    try {
      if (before && i > 0) {
        stopped = (await before({ wrote: { slot: todo[i - 1].slot, name: todo[i - 1].name }, done: [...done], left: todo.slice(i).map((m) => m.slot) })) || '';
        if (stopped) break;
      }
      if (onStart) onStart({ i: i + 1, n: todo.length, mode });
      await uploadOne(mode, ctx);
      done.push(mode.slot);
      alive.add(mode.slot);
    } catch (e) {
      failed = { slot: mode.slot, label: mode.label || mode.name, message: (e && e.message) || 'The upload failed.', error: e };
      break;
    }
  }
  const notUploaded = todo.filter((m) => !done.includes(m.slot) && !(failed && failed.slot === m.slot)).map((m) => m.slot);
  const redo = new Set([...notUploaded, ...(failed ? [failed.slot] : [])]);
  const lost = [...everErased].filter((n) => !alive.has(n) && !redo.has(n)).sort((a, b) => a - b);
  return { done, failed, stopped, notUploaded, skipped, lost, current };
}

export function resultText(label, res) {
  const parts = [];
  if (res.stopped) return [res.stopped, ...(res.lost.length ? [lostText(res.lost)] : [])].join(' ');
  if (res.failed) {
    parts.push(res.done.length ? `${label}: ${slotList(res.done)} finished.` : `${label}: no slots finished.`);
    parts.push(`Slot ${res.failed.slot} (${res.failed.label}) failed: ${res.failed.message}`);
    if (res.notUploaded.length) parts.push(`${slotList(res.notUploaded).replace(/^s/, 'S')} not uploaded.`);
    parts.push('Upload again to finish.');
  } else {
    parts.push(`Uploaded ${label} to ${slotList(res.done)}. Run ${res.done.length > 1 ? 'them' : 'it'} from the brain screen.`);
  }
  for (const m of res.skipped) parts.push(skippedText(m));
  if (res.lost.length) parts.push(lostText(res.lost));
  return parts.join(' ');
}

/* ---------- storage ---------- */

// One cache per build (named by tag) holds its files, and release.json is
// written last: a build with no release.json, or a missing listed file, is not
// a build. A download is verified in memory, stored, read back, and only then
// picked, so a crash at any earlier point leaves the previous build untouched.
const BUILD_PREFIX = 'scourge-bt-';
const META_CACHE = 'scourge-meta';
const CACHE_A = 'scourge-build-a';
const CACHE_B = 'scourge-build-b';
const POINTER_CACHE = 'scourge-build-pointer';
const POINTER_KEY = 'active';
const LEGACY_CACHE = 'scourge-build-v1';
const BUILDS_URL = '/builds';
// The tag the server calls Latest goes into a URL, so it only has to be a plain name.
const isTag = (t) => typeof t === 'string' && /^[A-Za-z0-9._-]{1,80}$/.test(t);
const SERVER_DOWN = "Couldn't reach the team's server. Check your connection and try again.";
const CAPTIVE_MESSAGE = "Couldn't read the release info. If you're on public Wi-Fi, open a web page first to sign in, then try again.";
const OFFLINE_DOWNLOAD = "Couldn't reach the download. Check your connection and try again.";

const cacheNameFor = (tag) => BUILD_PREFIX + encodeURIComponent(tag);

function toHex(buf) {
  return Array.from(new Uint8Array(buf), (b) => b.toString(16).padStart(2, '0')).join('');
}

async function sha256(bytes) {
  return toHex(await crypto.subtle.digest('SHA-256', bytes));
}

// undefined means nothing is stored. With strict, a storage error throws instead, so a list that
// couldn't be read is never mistaken for an empty one.
async function metaGet(key, strict = false) {
  try {
    if (!(await caches.has(META_CACHE))) return undefined;
    const res = await (await caches.open(META_CACHE)).match(key);
    return res ? await res.text() : undefined;
  } catch (e) {
    if (strict) throw e;
    return undefined;
  }
}

async function metaPut(key, text) {
  const cache = await caches.open(META_CACHE);
  await cache.put(key, new Response(text));
}

async function metaJson(key) {
  const t = await metaGet(key);
  if (t === undefined) return undefined;
  try { return JSON.parse(t); } catch (e) { return undefined; }
}

// A cache holds a usable build only if release.json and every file it lists are present.
async function readBuild(cacheName) {
  try {
    if (!(await caches.has(cacheName))) return null;
    const cache = await caches.open(cacheName);
    const metaRes = await cache.match('release.json');
    if (!metaRes) return null;
    const release = await metaRes.json();
    rememberRelease(release);
    const names = Object.keys((release && release.sha256) || {});
    const files = {};
    for (const name of names) {
      const res = await cache.match(name);
      if (!res) return null;
      files[name] = new Uint8Array(await res.arrayBuffer());
    }
    for (const need of REQUIRED) if (!files[need]) return null;
    return { release, files };
  } catch (e) {
    return null;
  }
}

async function readTag(cacheName) {
  try {
    if (!(await caches.has(cacheName))) return null;
    const res = await (await caches.open(cacheName)).match('release.json');
    const rel = res ? ((await res.json()) || {}) : {};
    const tag = rel.tag;
    rememberRelease(rel);
    return typeof tag === 'string' && tag ? tag : null;
  } catch (e) {
    return null;
  }
}

// Tags of builds in the per-build caches (a tag counts only if its cache has a release.json).
async function storedInLibrary() {
  let names = [];
  try { names = await caches.keys(); } catch (e) { return []; }
  const tags = [];
  for (const n of names) {
    if (!n.startsWith(BUILD_PREFIX)) continue;
    let tag;
    try { tag = decodeURIComponent(n.slice(BUILD_PREFIX.length)); } catch (e) { continue; }
    if (await readTag(n)) tags.push(tag);
  }
  return tags;
}

async function readPointer() {
  try {
    if (!(await caches.has(POINTER_CACHE))) return null;
    const cache = await caches.open(POINTER_CACHE);
    const res = await cache.match(POINTER_KEY);
    const name = res ? (await res.text()).trim() : '';
    return name === CACHE_A || name === CACHE_B ? name : null;
  } catch (e) {
    return null;
  }
}

// The single-build layout used before per-build caches.
async function legacyOrder() {
  const active = await readPointer();
  return active ? [active, active === CACHE_A ? CACHE_B : CACHE_A, LEGACY_CACHE] : [LEGACY_CACHE];
}

async function legacyBuild() {
  for (const name of await legacyOrder()) {
    const build = await readBuild(name);
    if (build) return build;
  }
  return null;
}

// Moves the old single build into the library so nothing is lost, then drops the old caches.
async function migrateLegacy() {
  try {
    const b = await legacyBuild();
    if (b && typeof b.release.tag === 'string' && b.release.tag) {
      if (!(await readBuild(cacheNameFor(b.release.tag)))) {
        await writeBuild(b.release.tag, b.files, JSON.stringify(b.release));
      }
      if (!(await metaGet('picked'))) await metaPut('picked', b.release.tag);
    } else if (b) {
      return; // no tag to file it under; leave it readable where it is
    }
    for (const n of [CACHE_A, CACHE_B, POINTER_CACHE, LEGACY_CACHE]) await caches.delete(n);
  } catch (e) { /* the old copy stays readable */ }
}

async function writeBuild(tag, files, metaText) {
  const target = cacheNameFor(tag);
  await caches.delete(target);
  try {
    const temp = await caches.open(target);
    for (const name of Object.keys(files)) await temp.put(name, new Response(files[name]));
    // release.json last: it is what makes the cache count as a build.
    await temp.put('release.json', new Response(metaText, { headers: { 'content-type': 'application/json' } }));
    if (!(await readBuild(target))) throw new Error('incomplete');
  } catch (e) {
    await caches.delete(target).catch(() => {});
    throw new Error("Couldn't save the download. The phone may be out of storage.");
  }
}

export async function listStored() {
  const tags = await storedInLibrary();
  const legacy = await legacyBuild();
  const lt = legacy && legacy.release.tag;
  if (typeof lt === 'string' && lt && !tags.includes(lt)) tags.push(lt);
  return tags;
}

export async function loadBuildByTag(tag) {
  const b = await readBuild(cacheNameFor(tag));
  if (b) return b;
  const legacy = await legacyBuild();
  return legacy && legacy.release.tag === tag ? legacy : null;
}

// The robot the Upload tab is on. Meteor until someone picks another.
export async function getRobot() {
  return knownRobot(await metaGet('robot')) || DEFAULT_ROBOT;
}
export async function setRobot(robot) {
  await metaPut('robot', robot);
}

// Each robot keeps its own picked build. Meteor's is under the name from before the robot picker.
const pickedKey = (robot) => (robot === DEFAULT_ROBOT ? 'picked' : `picked-${robot.toLowerCase()}`);

export async function getPicked(robot = DEFAULT_ROBOT) {
  const t = await metaGet(pickedKey(robot));
  return t ? t.trim() : null;
}

export async function setPicked(tag) {
  await metaPut(pickedKey(robotByTag(tag)), tag);
}

// The robot's picked build, else its newest stored one. Reading each build's notes first is what sorts them.
async function activeTag(robot) {
  const picked = await getPicked(robot);
  if (picked && (await readTag(cacheNameFor(picked)))) {
    const own = robotByTag(picked);
    if (own === robot) return picked;
    // From before the robot picker there was one pick. If it was another robot's build, it stays that robot's.
    if (!(await getPicked(own))) { try { await setPicked(picked); } catch (e) { /* that robot opens on its newest */ } }
  }
  const tags = ofRobot((await storedInLibrary()).map((t) => ({ tag: t })), robot).sort(newestFirst(robot));
  return tags.length ? tags[0].tag : null;
}

// Just the tag of the live build, without reading its (large) files. The
// Route Map tab asks for it on every open. Only Meteor has routes there, so that is the default.
export async function storedTag(robot = DEFAULT_ROBOT) {
  const t = await activeTag(robot);
  if (t) return t;
  for (const name of await legacyOrder()) {
    const tag = await readTag(name);
    if (tag && robotByTag(tag) === robot) return tag;
  }
  return null;
}

export async function loadBuild(robot = DEFAULT_ROBOT) {
  const t = await activeTag(robot);
  if (t) {
    const b = await readBuild(cacheNameFor(t));
    if (b) return b;
  }
  const old = await legacyBuild();
  return old && listedRobot(old.release) === robot ? old : null;
}

/* ---------- kept builds ---------- */

// null means the kept list could not be read, which blocks cleanup.
export async function getKept() {
  try {
    const text = await metaGet('kept', true);
    if (text === undefined) return {};
    const v = JSON.parse(text);
    return v && typeof v === 'object' && !Array.isArray(v) ? v : null;
  } catch (e) {
    return null;
  }
}

export const KEPT_RESET_TEXT = "The kept list couldn't be read, so it was started over. The old copy is saved as kept.bak.";
export const KEPT_UNREADABLE_TEXT = "Couldn't read the kept builds, so nothing was changed.";

// An unreadable kept list is only written over once a copy of it is saved as
// kept.bak, like the Mac's kept.json.bak.
export async function setKept(tag, name) {
  let kept = await getKept();
  if (!kept) {
    const old = await metaGet('kept');
    try {
      await metaPut('kept.bak', old === undefined ? '' : old);
      if ((await metaGet('kept.bak')) !== (old === undefined ? '' : old)) throw new Error('not saved');
    } catch (e) {
      throw new Error(KEPT_UNREADABLE_TEXT);
    }
    kept = {};
  }
  kept[tag] = name;
  await metaPut('kept', JSON.stringify(kept));
  return kept;
}

export async function removeKept(tag) {
  const kept = await getKept();
  if (!kept) throw new Error("Couldn't read the kept builds.");
  delete kept[tag];
  await metaPut('kept', JSON.stringify(kept));
  return kept;
}

/* ---------- published lists ---------- */

// One call to the server's /builds list: { latest, releases, full_builds }. Throws a plain message.
// A 401 sends the page to the sign-in screen.
async function loadBuildsIndex() {
  let res;
  try {
    res = await fetch(BUILDS_URL, apiInit({ cache: 'no-store' }));
  } catch (e) {
    throw new Error(SERVER_DOWN);
  }
  if (res.status === 401) { goToLogin(); throw new Error(SIGNED_OUT); }
  if (!res.ok) throw new Error(`Couldn't load the build list (error ${res.status}). Try again.`);
  let j;
  try { j = await res.json(); } catch (e) { throw new Error(CAPTIVE_MESSAGE); }
  if (!j || typeof j !== 'object' || Array.isArray(j) || j.ok === false) throw new Error(CAPTIVE_MESSAGE);
  return j;
}

// Same rules as the Mac: version 1, real build tags only, each tag once (the
// first wins), highest number first. An empty result counts as unreadable: the
// team never means to list no full builds, and taking it would let cleanup
// delete every one. Takes the list as text or as the parsed object.
function parseFullBuilds(input) {
  const j = typeof input === 'string' ? JSON.parse(input) : input;
  if (!j || typeof j !== 'object' || j.version !== 1 || !Array.isArray(j.builds)) throw new Error('bad shape');
  const seen = new Set();
  const builds = [];
  for (const b of j.builds) {
    if (!b || typeof b.tag !== 'string' || !isBuildTag(b.tag) || seen.has(b.tag)) continue;
    seen.add(b.tag);
    builds.push({ tag: b.tag, note: typeof b.note === 'string' ? b.note.trim() : '' });
  }
  if (!builds.length) throw new Error('no builds');
  return builds.sort(byNumberDesc);
}

// { builds, stale } or { builds: null } when never fetched and offline.
export async function loadFullBuilds() {
  try {
    const j = await loadBuildsIndex();
    const builds = parseFullBuilds(j.full_builds);
    try { await metaPut('full-builds', JSON.stringify(j.full_builds)); } catch (e) { /* offline copy is optional */ }
    return { builds, stale: false };
  } catch (e) {
    const cached = await metaGet('full-builds');
    if (cached) {
      try { return { builds: parseFullBuilds(cached), stale: true }; } catch (e2) { /* fall through */ }
    }
    return { builds: null, stale: false };
  }
}

export async function cachedFullBuilds() {
  const cached = await metaGet('full-builds');
  if (!cached) return null;
  try { return parseFullBuilds(cached); } catch (e) { return null; }
}

// The published builds in a /builds answer, newest first. Remembers which robot each is for.
function publishedIn(index) {
  return (Array.isArray(index.releases) ? index.releases : [])
    // Only robot builds: the Mac uploader's own releases share the repo.
    .filter((r) => r && isBuildTag(r.tag))
    .map((r) => { rememberListed(r); return { tag: r.tag, date: r.published_at || '' }; })
    .sort((a, b) => String(b.date).localeCompare(String(a.date)));
}

const cantReach = (index, robot) => Array.isArray(index.unreachable) && index.unreachable.includes(robot);

// Every published build of every robot, newest first. Throws a plain message, also when `robot`'s could not be read.
export async function loadPublished(robot) {
  const j = await loadBuildsIndex();
  if (cantReach(j, robot)) throw new Error(unreachableText(robot, false));
  if (!Array.isArray(j.releases)) throw new Error(CAPTIVE_MESSAGE);
  return publishedIn(j);
}

// The robot's newest build in a /builds answer, or null when it has none.
function newestIn(index, robot) {
  let fullBuilds = null;
  const published = publishedIn(index);
  try { fullBuilds = parseFullBuilds(index.full_builds); } catch (e) { /* fall back to the published list */ }
  return newestFor(robot, { latest: isTag(index.latest) ? index.latest : null, published, fullBuilds });
}

const noneText = (robot) => (robot === DEFAULT_ROBOT ? 'No robot build is published yet.' : `No ${robot} build is published yet.`);

/* ---------- checking and downloading ---------- */

const assetUrl = (tag, name) => `/asset?tag=${encodeURIComponent(tag)}&name=${encodeURIComponent(name)}`;

// Offline or unreadable answers never throw: the result has offline: true, and
// `error` holds a plain message when the cause was something other than no
// connection (for example a captive portal returning a web page). none: true means the list was read and this
// robot has no builds in it. unreachable: true means its builds could not be read, though the list was.
export async function checkLatest(robot = DEFAULT_ROBOT) {
  const have = ((await loadBuild(robot)) || {}).release || null;
  let text;
  try {
    const index = await loadBuildsIndex();
    const newest = newestIn(index, robot);
    if (!newest) {
      if (cantReach(index, robot)) return { release: have, isNew: false, offline: false, unreachable: true };
      return robot === DEFAULT_ROBOT
        ? { release: have, isNew: false, offline: true, error: noneText(robot) }
        : { release: null, isNew: false, offline: false, none: true };
    }
    const res = await fetch(assetUrl(newest, 'release.json'), apiInit({ cache: 'no-store' }));
    if (res.status === 401) { goToLogin(); throw new Error(SIGNED_OUT); }
    if (!res.ok) throw new Error('HTTP ' + res.status);
    text = await res.text();
  } catch (e) {
    const known = e && (e.message === CAPTIVE_MESSAGE || e.message === SIGNED_OUT);
    return known ? { release: have, isNew: false, offline: true, error: e.message } : { release: have, isNew: false, offline: true };
  }
  let release;
  try {
    release = JSON.parse(text);
  } catch (e) {
    return { release: have, isNew: false, offline: true, error: CAPTIVE_MESSAGE };
  }
  rememberRelease(release);
  const stored = await listStored();
  return { release, isNew: !stored.includes(release.tag), offline: false };
}

// Verifies and stores one build. getMeta() returns release.json text,
// getFile(name) returns bytes; both throw plain errors.
async function downloadBuild({ expectTag, getMeta, getFile }, onProgress) {
  const report = typeof onProgress === 'function' ? onProgress : () => {};
  const metaText = await getMeta();
  let release;
  try {
    release = JSON.parse(metaText);
  } catch (e) {
    throw new Error(CAPTIVE_MESSAGE);
  }
  if (!release || typeof release !== 'object') throw new Error(CAPTIVE_MESSAGE);
  rememberRelease(release);
  const hashes = release.sha256 || {};
  const names = Object.keys(hashes);
  for (const need of REQUIRED) {
    if (!names.includes(need)) throw new Error('Download was damaged (' + need + ' is missing).');
  }
  if (typeof release.tag !== 'string' || !release.tag || (expectTag && release.tag !== expectTag)) {
    throw new Error('Download was damaged (release.json is for a different build).');
  }

  const files = {};
  let done = 0;
  for (const name of names) {
    const bytes = await getFile(name);
    const actual = await sha256(bytes);
    if (actual !== String(hashes[name]).toLowerCase()) {
      throw new Error('Download was damaged (' + name + ' failed its SHA-256 check).');
    }
    files[name] = bytes;
    done += 1;
    report({ file: name, done, total: names.length, fraction: done / names.length });
  }

  // Everything verified. Store it, check it reads back complete, then pick it
  // as the final write.
  await migrateLegacy();
  await writeBuild(release.tag, files, metaText);
  try {
    await setPicked(release.tag);
  } catch (e) {
    await caches.delete(cacheNameFor(release.tag)).catch(() => {});
    throw new Error("Couldn't save the download. The phone may be out of storage.");
  }

  // Ask the browser not to clear the builds when space runs low. Don't wait
  // for the answer: some browsers show a prompt and never settle until it's
  // answered, which would leave the download looking stuck.
  try {
    if (navigator.storage && navigator.storage.persist) navigator.storage.persist().catch(() => {});
  } catch (e) { /* ignore */ }
  return { release, files };
}

// Bytes from the server, or a plain error. A 404 means the file is not there.
async function fetchBytes(url, name, offlineText) {
  let res;
  try {
    res = await fetch(url, apiInit({ cache: 'no-store' }));
  } catch (e) {
    throw new Error(offlineText);
  }
  if (res.status === 401) { goToLogin(); throw new Error(SIGNED_OUT); }
  if (res.status === 404) throw new Error('Download was damaged (' + name + ' is missing from the release).');
  if (!res.ok) throw new Error(offlineText);
  return new Uint8Array(await res.arrayBuffer());
}

/**
 * Downloads, verifies and picks the build `tag`, every file through the server's /asset route and
 * checked against that build's release.json.
 */
export function downloadByTag(tag, { onProgress } = {}) {
  const get = (name) => fetchBytes(assetUrl(tag, name), name, "Couldn't finish the download (" + name + '). Check your connection and try again.');
  return downloadBuild({
    expectTag: tag,
    getMeta: async () => new TextDecoder().decode(await get('release.json')),
    getFile: get,
  }, onProgress);
}

// The robot's newest build (newestFor).
export async function downloadLatest(onProgress, robot = DEFAULT_ROBOT) {
  let index;
  try {
    index = await loadBuildsIndex();
  } catch (e) {
    throw e && (e.message === SIGNED_OUT || e.message === CAPTIVE_MESSAGE) ? e : new Error(OFFLINE_DOWNLOAD);
  }
  const newest = newestIn(index, robot);
  if (!newest) throw new Error(cantReach(index, robot) ? unreachableText(robot, false) : noneText(robot));
  return downloadByTag(newest, { onProgress });
}

// Run only after a good download. Never deletes while a list is unknown.
export async function cleanupStored({ robot = DEFAULT_ROBOT, newestTag }) {
  try {
    const [stored, fullBuilds, kept, picked] = [await listStored(), await cachedFullBuilds(), await getKept(), await getPicked(robot)];
    const doomed = cleanupPlan({ robot, stored, newestTag, fullBuilds, kept, picked });
    for (const t of doomed) await caches.delete(cacheNameFor(t));
    return doomed;
  } catch (e) {
    return [];
  }
}
