const assert = require('node:assert/strict');
const {Engine, validateState} = require('../TeslaLocal.swiftpm/Sources/AppModule/Resources/analysis.js');
const vin = '5YJYGDEE0LF000001', base = Date.now() - 600000;
const history = () => [{id: 'historical-trip', start: base - 40 * 86400000, end: base - 40 * 86400000 + 600000, distanceKm: 20, startSOC: 80, endSOC: 70}];
const feed = samples => { const e = new Engine(); e.state.settings.vin = vin; e.state.trips = history(); let now = base;
  for (const [dt, g] of samples) { now += dt; e.charge({at: now, receivedAt: now, ...g}, now); } return e; };
const reload = state => { const r = new Engine(); const v = r.load(JSON.parse(JSON.stringify(state)), {resumeActive: true}); return [r, v]; };

// 1) Writer: a 1% dip right after plug-in no longer produces a start above the end.
const dipActive = feed([[0, {charging: 7, soc: 50}], [30000, {charging: 5, soc: 49, addedKWh: 0.1}]]);
assert.equal(dipActive.state.activeCharge.startSOC, 49);
assert.equal(dipActive.state.activeCharge.startSOCConflict, 50);
assert.doesNotThrow(() => reload(dipActive.state), 'in-progress charge with a dip must reload');
const dipDone = feed([[0, {charging: 7, soc: 50}], [30000, {charging: 5, soc: 49, addedKWh: 0.1}], [200000, {charging: 7, soc: 48, addedKWh: 0.2}]]);
const [afterDip] = reload(dipDone.state);
assert.equal(afterDip.state.trips[0].id, 'historical-trip');
assert.equal(afterDip.state.charges.length, 1);

// 2) Reader: a store already written by v1.84 with end < start loads, keeps the row and its original start.
const legacy = feed([[0, {charging: 7, soc: 60}], [30000, {charging: 5, soc: 61, addedKWh: 1}], [60000, {charging: 6, soc: 70, addedKWh: 6}]]).state;
legacy.charges[0].startSOC = 72; legacy.charges[0].endSOC = 70;
const [fixed, view] = reload(legacy);
assert.equal(fixed.state.charges.length, 1, 'repaired, not removed');
assert.equal(fixed.state.charges[0].startSOC, null);
assert.equal(fixed.state.charges[0].startSOCConflict, 72);
assert.equal(view.loadReport.repaired, 1);
assert.equal(fixed.state.trips.length, 1);

// 3) Any other bad row is quarantined unchanged; the rest of the history stays usable and nothing is deleted.
const mixed = JSON.parse(JSON.stringify(legacy));
mixed.trips.push({id: 'broken-trip', start: base, end: base - 1, distanceKm: 3});
mixed.tires = [{at: base, values: [2.9, 2.9, 2.9]}];
mixed.groups.ghost = {at: 'not-a-number'};
const [held, heldView] = reload(mixed);
assert.deepEqual(held.state.trips.map(t => t.id), ['historical-trip']);
assert.equal(held.state.tires.length, 0);
assert.equal(held.state.groups.ghost, undefined, 'live snapshot cache is re-read, not kept');
assert.deepEqual(held.state.quarantinedRecords.map(q => q.kind).sort(), ['tires', 'trips']);
assert.equal(held.state.quarantinedRecords.find(q => q.kind === 'trips').row.id, 'broken-trip');
assert.equal(heldView.loadReport.quarantined, 2);
const [again, againView] = reload(held.state);
assert.equal(again.state.quarantinedRecords.length, 2, 'quarantine is saved with the store');
assert.equal(againView.loadReport.quarantined, 0, 'already held rows are not reported twice');

// 4) Backup restore uses the same lenient path.
assert.doesNotThrow(() => validateState(JSON.parse(JSON.stringify(mixed))));
// 5) Structural damage still fails closed so the original file is protected.
assert.throws(() => new Engine().load({schema: 2, settings: {}, groups: {}}), /지원하지 않는 백업 형식/);
console.log('PASS: SOC dip at plug-in saves a loadable charge, legacy end<start rows repaired, bad rows quarantined not locked, structural damage still protected');
