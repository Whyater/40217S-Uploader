import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { ROBOTS, robotOf, listedRobot, isBuildTag, isOldTag, uploadStop } from '../robots.js';

// The same table is checked by the Windows and Mac apps, so the three can't drift apart.
const cases = JSON.parse(readFileSync(new URL('./fixtures/robots.json', import.meta.url), 'utf8'));

test('three robots, Meteor first', () => {
  assert.deepEqual(ROBOTS, ['Meteor', 'Chronos', 'Supernova']);
});

for (const c of cases) {
  test(`robotOf ${c.tag}: ${c.case}`, () => {
    assert.equal(robotOf(c), c.robot || null);
  });
}

test('robotOf survives missing and odd input', () => {
  for (const x of [undefined, null, {}, { tag: 5, notes: {}, title: [] }]) assert.equal(robotOf(x), null);
});

test('a build that names no robot is listed by its tag, Meteor for plain tags', () => {
  assert.equal(listedRobot({ tag: 'build-930-abc1234', notes: 'Built from abc1234: Practice arm' }), 'Meteor');
  assert.equal(listedRobot({ tag: 'supernova-build-12-abc1234', notes: 'Built from abc1234: Build 12' }), 'Supernova');
  assert.equal(listedRobot({ tag: 'build-601-427398c', title: 'Chronos (Build 601)' }), 'Chronos');
});

test('build tags: plain, or with a robot this app knows', () => {
  for (const t of ['build-1-abcdef0', 'supernova-build-3-abcdef0', 'chronos-build-930-abcdef0']) assert.equal(isBuildTag(t), true, t);
  for (const t of ['nova-build-3-abcdef0', 'fireball-build-3-abcdef0', 'meteor-build-3-abcdef0', 'build-3-ABCDEF0', 'build-3-abcdef', 'supernova-3-abcdef0', 'mac-uploader-1.12.2', 'xsupernova-build-3-abcdef0', '', null]) assert.equal(isBuildTag(t), false, String(t));
});

test('old tags: only those of a robot the team no longer has', () => {
  assert.equal(isOldTag('fireball-build-12-abc1234'), true);
  for (const t of ['build-12-abc1234', 'supernova-build-12-abc1234', 'fireball', '', null]) assert.equal(isOldTag(t), false, String(t));
});

test('the stop says in plain words which robot the build is for', () => {
  const chronos = { tag: 'build-877-eb0aff9', notes: 'Built from eb0aff9: Chronos' };
  assert.equal(uploadStop(chronos, 'Chronos'), '');
  assert.equal(uploadStop(chronos, 'Meteor'), 'Build 877 is for Chronos, but Meteor is picked. Pick Chronos to upload it.');
  assert.equal(uploadStop({ tag: 'build-930-abc1234', notes: 'Built from abc1234: Practice arm' }, 'Meteor'),
    "Build 930 doesn't say which robot it is for, so it can't be uploaded.");
  assert.notEqual(uploadStop(null, 'Meteor'), '');
  assert.notEqual(uploadStop(chronos, undefined), '');
});
