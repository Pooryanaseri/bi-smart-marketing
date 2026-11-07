// lib/freshness.mjs: how old the latest sale is, in Tehran business days, against the analysis date.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { staleSales } from '../src/lib/freshness.mjs';

test('fresh today or yesterday; stale from two days; a Tehran evening counts as that day; nothing when never sold', () => {
  assert.equal(staleSales('2026-11-07T08:00:00Z', '2026-11-07'), null);
  assert.equal(staleSales('2026-11-06T08:00:00Z', '2026-11-07'), null);
  const s = staleSales('2026-11-04T08:00:00Z', '2026-11-07');
  assert.equal(s.days, 3);
  assert.match(s.text, /^۳ روز است فروشی ثبت نشده/);
  assert.equal(staleSales('2026-11-05T21:00:00Z', '2026-11-07'), null, '00:30 on the 6th in Tehran: yesterday');
  assert.equal(staleSales(null, '2026-11-07'), null);
  assert.equal(staleSales('2026-11-10T08:00:00Z', '2026-11-07'), null, 'a demo pinned to a past date never alarms');
});
