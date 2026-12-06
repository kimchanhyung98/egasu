import assert from 'node:assert/strict';
import { test } from 'node:test';
import { compactResetClock } from '../src/data/demo.ts';

test('compact reset clocks match the app list format around the preview date', () => {
  assert.equal(compactResetClock('Resets today at 18:20'), '18:20');
  assert.equal(compactResetClock('Resets tomorrow at 08:52'), 'Tue 08:52');
  assert.equal(compactResetClock('By Oct 27 at 10:00'), 'Tue 10:00');
  assert.equal(compactResetClock('Resets Oct 30 at 10:23'), 'Fri 10:23');
  assert.equal(compactResetClock('Resets Nov 10 at 10:00'), 'Nov 10');
  assert.equal(compactResetClock('Resets Jan 1 at 09:00'), 'Jan 1');
  assert.equal(compactResetClock(undefined), undefined);
});
