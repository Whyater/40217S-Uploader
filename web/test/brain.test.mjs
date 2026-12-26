// Which robot the Brain is on: the rule, reading the names off a (pretend) Brain, and that nothing is sent on a no.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { BRAIN_CHECK, NAMED_SLOTS, ROBOTS, ROBOT_SLOTS, brainQuestion, notUploaded, uploadLabel } from '../robots.js';
import { checkBrain, slotModes } from '../releases.js';
import { readProgramNames, uploadProgram } from '../protocol/index.js';
import { generateIni } from '../protocol/program.js';
import { fakeBrain } from './protocol/helpers.js';

const fast = { readTimeoutMs: 100 };
const ini = (slot, name) => generateIni({ slot: slot - 1, name, ideVersion: '4.2.2' });
const holding = (programs, opts = {}) => fakeBrain({ onBoard: Object.fromEntries(programs.flatMap(([slot, name]) => [[`slot_${slot}.bin`, 'x'], [`slot_${slot}.ini`, ini(slot, name)]])), ...opts });
const never = async () => assert.fail('asked, but should not have');

// The Windows and Mac apps are checked against the same table.
const cases = JSON.parse(readFileSync(new URL('./fixtures/brains.json', import.meta.url), 'utf8'));
for (const c of cases) {
  test(`brainQuestion: ${c.case}`, () => {
    const q = brainQuestion(c.programs && c.programs.map(([slot, name]) => ({ slot, name })), c.picked);
    assert.equal(q ? q.kind : '', c.kind);
    for (const key of ['title', 'text', 'go']) if (c[key]) assert.equal(q[key], c[key]);
    if (c.not) assert.equal(notUploaded(q, c.picked), c.not);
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
  assert.deepEqual(await checkBrain('Fireball', read([[1, 'Fireball']]), never), { go: true, why: '' });
  const asked = [];
  const answer = (yes) => async (q) => { asked.push(q.kind); return yes; };
  assert.deepEqual(await checkBrain('Fireball', read([[1, 'Scourge']]), answer(false)), { go: false, why: "Nothing was uploaded. This Brain looks like Meteor's, and Fireball is picked." });
  assert.deepEqual(await checkBrain('Meteor', read([[1, 'Fireball']]), answer(true)), { go: true, why: '' });
  assert.equal((await checkBrain('Fireball', read([]), answer(undefined))).go, false, 'only a plain yes counts');
  assert.equal((await checkBrain('Fireball', async () => { throw new Error('no answer'); }, answer(false))).go, false);
  assert.deepEqual(asked, ['other', 'other', 'new', 'unread']);
});

test('a new Brain is asked about once: after the upload it is known', async () => {
  const brain = fakeBrain();
  await uploadProgram(brain.port, { bin: new Uint8Array(40), slot: 3, name: 'Fireball First Steps', ...fast });
  const kept = holding([[3, /name = (.*)/.exec(Buffer.from(brain.files['1/slot_3.ini'].data).toString())[1]]]);
  assert.deepEqual(await checkBrain('Fireball', () => readProgramNames(kept.port, NAMED_SLOTS, fast), never), { go: true, why: '' });
});

test('switched off for a robot, nothing is read or asked and the button is as before', async () => {
  BRAIN_CHECK.Meteor = false;
  try {
    assert.deepEqual(await checkBrain('Meteor', never, never), { go: true, why: '' });
    assert.equal(uploadLabel('Meteor'), 'Upload to Robot');
    assert.equal(uploadLabel('Fireball'), 'Upload to FIREBALL');
  } finally { BRAIN_CHECK.Meteor = true; }
});
