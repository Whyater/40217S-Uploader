// Which robot the Brain is on: the rule, reading the names off a (pretend) Brain, and that nothing is sent on a no.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { BRAIN_CHECK, NAMED_SLOTS, ROBOTS, ROBOT_SLOTS, brainAgain, brainMoved, brainQuestion, notUploaded, uploadLabel } from '../robots.js';
import { checkBrain, checkBrainAgain, resultText, runSlotUploads, slotModes } from '../releases.js';
import { readProgramNames, uploadProgram } from '../protocol/index.js';
import { generateIni } from '../protocol/program.js';
import { fakeBrain } from './protocol/helpers.js';

const fast = { readTimeoutMs: 100 };
const ini = (slot, name) => generateIni({ slot: slot - 1, name, ideVersion: '4.2.2' });
const holding = (programs, opts = {}) => fakeBrain({ onBoard: Object.fromEntries(programs.flatMap(([slot, name]) => [[`slot_${slot}.bin`, 'x'], [`slot_${slot}.ini`, ini(slot, name)]])), ...opts });
const never = async () => assert.fail('asked, but should not have');

// The Windows and Mac apps are checked against the same table.
const cases = JSON.parse(readFileSync(new URL('./fixtures/brains.json', import.meta.url), 'utf8'));
const listed = (rows) => (rows || []).map(([slot, name]) => ({ slot, name }));
for (const c of cases) {
  test(`brainQuestion: ${c.case}`, () => {
    const q = brainQuestion(c.programs && c.programs.map(([slot, name]) => ({ slot, name })), c.picked, listed(c.part));
    assert.equal(q ? q.kind : '', c.kind);
    for (const key of ['title', 'text', 'go']) if (c[key]) assert.equal(q[key], c[key]);
    if (c.not) assert.equal(notUploaded(q, c.picked), c.not);
  });
}

// A second look during the upload: the same table for all three apps again.
for (const c of JSON.parse(readFileSync(new URL('./fixtures/brain-moves.json', import.meta.url), 'utf8'))) {
  test(`brainAgain: ${c.case}`, () => {
    const now = brainQuestion(c.programs && listed(c.programs), c.picked, listed(c.part));
    assert.equal(brainAgain(c.was, now, c.picked, listed(c.programs), c.wrote && listed([c.wrote])[0]), c.then);
    if (c.text) assert.equal(brainMoved(now, c.picked, c.done, c.left), c.text);
  });
}

test('every name the app gives a program is known again as its robot', () => {
  for (const robot of ROBOTS) {
    const slots = slotModes(null, robot).map((m) => m.slot);
    assert.deepEqual(ROBOT_SLOTS[robot], robot === 'Meteor' ? [...slots, 8] : slots);
    for (const m of slotModes(null, robot)) {
      assert.ok(NAMED_SLOTS.includes(m.slot), `slot ${m.slot} is looked at`);
      assert.ok(m.name.length <= 20, m.name);
      assert.equal(brainQuestion([{ slot: m.slot, name: m.name }], robot), null, m.name);
      for (const other of ROBOTS.filter((r) => r !== robot)) assert.equal(brainQuestion([{ slot: m.slot, name: m.name }], other).robot, robot);
    }
  }
});

test('the Windows app carries scripts/read_brain.py as it is', () => {
  const at = (f) => readFileSync(new URL(`../../${f}`, import.meta.url), 'utf8').replaceAll('\r\n', '\n');
  assert.ok(at('ScourgeUploader.ps1').includes(`@'\n${at('scripts/read_brain.py')}'@`));
});

test('reads the names off the Brain and writes nothing', async () => {
  const brain = holding([[1, 'Scourge'], [2, 'Scourge Auton Test'], [5, 'Clawbot'], [8, 'Scourge Tester']]);
  assert.deepEqual(await readProgramNames(brain.port, NAMED_SLOTS, fast),
    [{ slot: 1, name: 'Scourge' }, { slot: 2, name: 'Scourge Auton Test' }, { slot: 8, name: 'Scourge Tester' }]);
  const sent = brain.packets.map((p) => p.cmd);
  for (const writes of ['13', '15', '18', '1b']) assert.ok(!sent.includes(writes), `sent ${writes}`);
  assert.ok(brain.packets.filter((p) => p.cmd === '11').every((p) => p.payload[0] === 2), 'only downloads were started');
  assert.equal(sent.filter((c) => c === '12').length, 3, 'each one was ended');
  assert.equal(brain.port.readable.locked || brain.port.writable.locked, false, 'the port is free for the upload');
});

test('a small packet size: the name is put together from pieces', async () => {
  assert.deepEqual(await readProgramNames(holding([[1, 'Fireball First Steps']], { maxPacket: 30 }).port, [1], fast), [{ slot: 1, name: 'Fireball First Steps' }]);
});

test('over a linked controller it reads too, and leaves the radio channel alone', async () => {
  const brain = holding([[1, 'Fireball']], { product: 0x11, flags: 0x02 });
  assert.deepEqual(await readProgramNames(brain.port, [1], fast), [{ slot: 1, name: 'Fireball' }]);
  assert.ok(!brain.packets.some((p) => p.cmd === '10'));
});

test('an empty Brain is an answer, a silent one is an error, and neither hangs', async () => {
  assert.deepEqual(await readProgramNames(fakeBrain().port, NAMED_SLOTS, fast), []);
  const start = Date.now();
  await assert.rejects(readProgramNames(holding([[1, 'Fireball']], { silentAfter: 3 }).port, NAMED_SLOTS, fast));
  await assert.rejects(readProgramNames(holding([[1, 'Fireball'], [2, 'Fireball Skills']]).port, NAMED_SLOTS, { ...fast, limitMs: -1 }), /./);
  assert.ok(Date.now() - start < 3000);
});

test('the right Brain is never asked about, the wrong one always', async () => {
  const read = (programs) => () => readProgramNames(holding(programs).port, NAMED_SLOTS, fast);
  assert.deepEqual(await checkBrain('Fireball', read([[1, 'Fireball']]), never), { go: true, why: '', was: 'Fireball' });
  const asked = [];
  const answer = (yes) => async (q) => { asked.push(q.kind); return yes; };
  assert.deepEqual(await checkBrain('Fireball', read([[1, 'Scourge']]), answer(false)), { go: false, why: "Nothing was uploaded. This Brain looks like Meteor's, and Fireball is picked.", was: 'Meteor' });
  assert.deepEqual(await checkBrain('Meteor', read([[1, 'Fireball']]), answer(true)), { go: true, why: '', was: 'Fireball' });
  assert.equal((await checkBrain('Fireball', read([]), answer(undefined))).go, false, 'only a plain yes counts');
  assert.equal((await checkBrain('Fireball', async () => { throw new Error('no answer'); }, answer(false))).go, false);
  assert.deepEqual(asked, ['other', 'other', 'new', 'unread']);
});

test('a new Brain is asked about once: after the upload it is known', async () => {
  const brain = fakeBrain();
  await uploadProgram(brain.port, { bin: new Uint8Array(40), slot: 3, name: 'Fireball First Steps', ...fast });
  const kept = holding([[3, /name = (.*)/.exec(Buffer.from(brain.files['1/slot_3.ini'].data).toString())[1]]]);
  assert.deepEqual(await checkBrain('Fireball', () => readProgramNames(kept.port, NAMED_SLOTS, fast), never), { go: true, why: '', was: 'Fireball' });
});

test('the cable is moved to another robot during slot 1: nothing more is sent, and the line says what was', async () => {
  const slots = slotModes(null, 'Fireball');
  const release = { tag: 'fireball-build-12-abc1234', name: 'Fireball (Build 12)', notes: 'Built from abc1234: Fireball\n\nRobot: Fireball' };
  const build = { tag: release.tag, release, files: Object.fromEntries(['cold.package.bin', 'project.pros', ...slots.map((m) => m.hot)].map((f) => [f, 'x'])) };
  const run = async (boards, ask = never) => {
    let look = 0;
    const read = () => readProgramNames(holding(boards[Math.min(look++, boards.length - 1)]).port, NAMED_SLOTS, fast);
    const sent = [];
    let { was } = await checkBrain('Fireball', read, never);
    const res = await runSlotUploads(build, async (m) => { sent.push(m.slot); }, {
      robot: 'Fireball',
      before: async (at) => { const r = await checkBrainAgain('Fireball', was, read, ask, at); was = r.was; return r.go ? '' : r.why; },
    });
    return { sent, look, text: resultText('Build 12', res), res };
  };
  const mine = [[1, 'Fireball'], [2, 'Fireball Skills']];
  const same = await run([mine]);
  assert.deepEqual([same.sent, same.look], [[1, 2, 3, 8], 4], 'the same Brain is looked at before every slot and gets them all');
  const moved = await run([mine, [[1, 'Scourge']]]);
  assert.deepEqual(moved.sent, [1]);
  assert.equal(moved.text, "Slot 1 done. Slots 2, 3, and 8 not uploaded. This Brain looks like Meteor's, and Fireball is picked. Check which robot is plugged in, then upload again.");
  const late = await run([mine, mine, mine, [[1, 'Scourge']]]);
  assert.deepEqual(late.sent, [1, 2, 3]);
});

test('the cable is moved while the question is up: a yes sends nothing to the other robot', async () => {
  let look = 0;
  const read = async () => { if (look++ === 0) throw new Error('no answer'); return [{ slot: 1, name: 'Scourge' }]; };
  const got = await checkBrain('Fireball', read, async () => true);
  assert.deepEqual([got.go, look], [false, 2]);
  assert.match(got.why, /^Nothing was uploaded\. This Brain looks like Meteor's/);
});

test('a Brain that stops answering during an upload is read once more, then asked about', async () => {
  const kinds = [];
  let look = 0;
  const silent = async () => { look++; throw new Error('no answer'); };
  const at = { wrote: { slot: 1, name: 'Fireball' }, done: [1], left: [2, 3, 8] };
  const no = await checkBrainAgain('Fireball', 'Fireball', silent, async (q) => { kinds.push(q.kind); return false; }, at);
  assert.deepEqual([no.go, look, kinds], [false, 2, ['unread']]);
  assert.match(no.why, /^Slot 1 done\. Slots 2, 3, and 8 not uploaded\. The app couldn't read this Brain again\./);
  assert.deepEqual(await checkBrainAgain('Fireball', 'Fireball', silent, async () => true, at), { go: true, why: '', was: 'unread' });
  assert.equal((await checkBrainAgain('Fireball', 'unread', silent, never, at)).go, true, 'one yes is enough');
});

test('after a yes, the right Brain is remembered: what comes later is asked about again', async () => {
  const at = { wrote: { slot: 1, name: 'Fireball' }, done: [1], left: [2, 3, 8] };
  const read = (rows) => async () => rows;
  const { was } = await checkBrainAgain('Fireball', 'Meteor', read([{ slot: 1, name: 'Fireball' }]), never, at);
  assert.equal(was, 'Fireball');
  assert.equal((await checkBrainAgain('Fireball', was, read([{ slot: 1, name: 'Scourge' }]), never, at)).go, false);
});

test('a reading that stops half way gives what it read', async () => {
  const start = holding([[1, 'Scourge'], [2, 'Scourge Auton Test']], { silentAfter: 10 });
  const names = await readProgramNames(start.port, NAMED_SLOTS, fast).then(() => null, (e) => e.programs);
  assert.deepEqual(names, [{ slot: 1, name: 'Scourge' }]);
  const got = await checkBrain('Fireball', async () => { throw Object.assign(new Error('x'), { programs: names }); }, async (q) => { assert.equal(q.kind, 'other'); return false; });
  assert.equal(got.go, false);
});

test('switched off for a robot, nothing is read or asked and the button is as before', async () => {
  BRAIN_CHECK.Meteor = false;
  try {
    assert.deepEqual(await checkBrain('Meteor', never, never), { go: true, why: '', was: null });
    assert.equal(uploadLabel('Meteor'), 'Upload to Robot');
    assert.equal(uploadLabel('Fireball'), 'Upload to FIREBALL');
  } finally { BRAIN_CHECK.Meteor = true; }
});
