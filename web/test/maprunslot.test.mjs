import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

// The map page's pure block, the same way tools/autopath/map_check.mjs loads it.
const html = readFileSync(fileURLToPath(new URL('../map.html', import.meta.url)), 'utf8');
const code = html.slice(html.indexOf('/*<pure>*/') + 10, html.indexOf('/*</pure>*/'));
const AP = new vm.Script('(function(){' + code + '\nreturn AP;})()').runInThisContext();

const run = (id, build, secs) => ({ id, kind: 'run', build, samples: [{ t: 0, x: 0, y: 0, h: 0 }, { t: secs * 1000, x: 5, y: 0, h: 0 }], marks: [], events: [] });
const pred = (id, slot, name) => ({ id, slot, name, side: 'L', total_ms: 15000, samples: [{ t: 0, x: 0, y: 0, h: 0 }, { t: 900, x: 1, y: 0, h: 0 }], events: [] });

test('a long run lists under Skills, not AWP; a Skills label or RECF label picks its tab; the rest stay on AWP', () => {
  const m = AP.buildModel({
    mapData: { time_unit: 'ms', sessions: [run('awp', 'AWP mirror', 14.5), run('skills', 'Skills', 44.4), run('long', 'AWP mirror', 45), run('early', ' skills ', 6), run('recf', 'RECF right', 12)] },
    simulated: { schema: 1, routes: [pred('awp-L', null, 'AWP'), pred('skills', 'skills', 'Skills'), pred('recf', 'recf', 'RECF: right Goal + roller')] },
  });
  const entries = AP.routeEntries(m), listed = (key) => m.sessions.filter((s) => AP.belongs(entries, entries.find((e) => e.key === key), s)).map((s) => s.id).sort();
  assert.deepEqual(listed('awp'), ['awp']);
  assert.deepEqual(listed('skills'), ['early', 'long', 'skills']);
  assert.deepEqual(listed('p-recf'), ['recf']);
});

test('with no Skills prediction in the data, a long run stays under AWP so it can still be opened', () => {
  const m = AP.buildModel({ mapData: { time_unit: 'ms', sessions: [run('skills', 'Skills', 44.4)] }, simulated: { schema: 1, routes: [pred('awp-L', null, 'AWP')] } });
  const entries = AP.routeEntries(m);
  assert.equal(AP.belongs(entries, entries[0], m.sessions[0]), true);
});

// The route list comes from the prediction: every Skills routine and every built-in match routine is its own tab, and a
// run finds its tab by the controller label the prediction gives for it.
const own = (id, slot, name, more) => ({ ...pred(id, slot, name), ...more });
const all = () => ({ schema: 1, routes: [
  own('awp-L', null, 'AWP', { label: 'AWP mirror' }), own('awp-R', null, 'AWP', { side: 'R', label: 'AWP mirror' }),
  own('backup-L', 'backup', 'BACKUP', { builtin: true, label: 'BACKUP' }), own('backup-R', 'backup', 'BACKUP', { side: 'R', builtin: true, label: 'BACKUP' }),
  own('skills', 'skills', 'Skills', { field: 'skills', label: 'Skills' }), own('oskills', 'oskills', 'OSkills', { field: 'skills', label: 'OSkills' }),
  own('skills55', 'skills55', 'Skills 5+5', { field: 'skills', label: 'Skills 5+5' }),
  own('zskills', 'zskills', 'ZSkills', { field: 'skills', label: 'ZSkills' }),
  own('recf', 'recf', 'RECF: right Goal + roller', { field: 'pinnacle', label: 'RECF right' }),
  own('taught-A-L', 'A', 'Taught A', { label: 'Taught A' })] });

test('every route in the prediction is its own tab, in the file order of its group, even one this page has never heard of', () => {
  const entries = AP.routeEntries(AP.buildModel({ simulated: all() }));
  assert.deepEqual(entries.map((e) => e.label), ['AWP', 'BACKUP', 'Skills', 'OSkills', 'Skills 5+5', 'ZSkills', 'RECF: right Goal + roller', 'Taught A']);
  assert.deepEqual(entries.filter((e) => e.field === 'skills').map((e) => [e.key, e.fixed]), [['skills', true], ['oskills', true], ['skills55', true], ['zskills', true]]);
  const backup = entries.find((e) => e.slot === 'backup');
  assert.deepEqual(Object.keys(backup.sim).sort(), ['L', 'R']);
  assert.equal(backup.taught, false);
});

test('a run is listed under the route with its label; a long run is never a match routine; old files keep the old rules', () => {
  const sessions = [run('awp', 'AWP mirror', 14.5), run('long', 'AWP mirror', 45), run('bk', 'BACKUP', 7), run('o', 'OSkills', 45), run('s55', 'Skills 5+5', 50), run('z', ' zskills ', 44), run('s', 'Skills', 44), run('recf', 'RECF right', 12)];
  const m = AP.buildModel({ mapData: { time_unit: 'ms', sessions }, simulated: all() });
  const entries = AP.routeEntries(m), listed = (key) => m.sessions.filter((s) => AP.belongs(entries, entries.find((e) => e.key === key), s)).map((s) => s.id).sort();
  assert.deepEqual(listed('awp'), ['awp']);
  assert.deepEqual(listed('backup'), ['bk']);
  assert.deepEqual(listed('skills'), ['long', 's']);
  assert.deepEqual(listed('oskills'), ['o']);
  assert.deepEqual(listed('skills55'), ['s55']);
  assert.deepEqual(listed('zskills'), ['z']);
  assert.deepEqual(listed('p-recf'), ['recf']);
  // A prediction from before routes carried labels, with one Skills route: every long run is a Skills run.
  const old = AP.buildModel({ mapData: { time_unit: 'ms', sessions }, simulated: { schema: 1, routes: [pred('awp-L', null, 'AWP'), pred('skills', 'skills', 'Skills')] } });
  const oe = AP.routeEntries(old), oldListed = (key) => old.sessions.filter((s) => AP.belongs(oe, oe.find((e) => e.key === key), s)).map((s) => s.id).sort();
  assert.deepEqual(oe.map((e) => e.label), ['AWP', 'Skills']);
  assert.deepEqual(oldListed('skills'), ['long', 'o', 's', 's55', 'z']);
  assert.deepEqual(oldListed('awp'), ['awp', 'bk', 'recf']);
});
