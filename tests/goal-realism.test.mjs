// lib/goal-realism.mjs: which goal period the store's history can carry, and the owner's figure against that history.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { horizonFacts, judgeTarget, pastWindows } from '../src/lib/goal-realism.mjs';

const flat = (n, v = 10) => Array.from({ length: n }, () => v);

test('past windows are measured as a goal is: actual against the 90-day run rate just before', () => {
  // 3 months of 10, then 3 months of 12: the one 3-month window after a full run rate grew 20%
  const w = pastWindows([10, 10, 10, 12, 12, 12], 3);
  assert.equal(w.count, 1);
  assert.ok(Math.abs(w.best - 0.2) < 1e-9);
  assert.equal(pastWindows([10, 10, 10, 12, 12], 3).count, 0, 'a window needs its 3 months of run rate and all its months');
  assert.equal(pastWindows([0, 0, 0, 5, 5, 5], 3).count, 0, 'no positive run rate, no growth');
});

test('the proposed period: the longest the history has shown at least three times; honest when it is short', () => {
  const long = horizonFacts({ buckets: flat(39), first_sale: '2023-08-01' });
  assert.deepEqual(long.horizons.map((x) => [x.months, x.level]), [[3, 'high'], [6, 'high'], [12, 'high']]);
  assert.equal(long.recommended, 12);
  // 18 months: rolling 12-month windows overlap, so they are one piece of evidence, not four
  const s18 = horizonFacts({ buckets: flat(18), first_sale: '2025-04-01' });
  assert.deepEqual(s18.horizons.map((x) => [x.months, x.windows.count, x.windows.separate, x.level]), [[3, 13, 5, 'high'], [6, 10, 2, 'medium'], [12, 4, 1, 'medium']]);
  assert.equal(s18.recommended, 3);
  const mid = horizonFacts({ buckets: flat(12), first_sale: '2026-01-01' });
  assert.deepEqual(mid.horizons.map((x) => x.level), ['high', 'medium', 'low']);
  assert.equal(mid.recommended, 3);
  assert.match(mid.horizons[2].evidence, /۱۵ ماه فروش/);
  const young = horizonFacts({ buckets: flat(6), first_sale: '2026-05-01' });
  assert.equal(young.recommended, 3, 'one window seen: medium, still the longest shown');
  const none = horizonFacts({ buckets: flat(2), first_sale: '2026-09-01' });
  assert.equal(none.recommended, 3, 'never a single month');
  assert.match(none.why, /کوتاه‌ترین دوره/);
  assert.match(horizonFacts({ buckets: [1, 30, 2, 40, 1, 35], first_sale: 'x' }).volatility, /نوسان/);
});

test('the owner\'s figure: below trend, realistic, a stretch seen before, beyond the history, or unproven', () => {
  const p = { baseline: 100_000_000, proposed: 120_000_000 };
  const w = { count: 5, median: 0.05, best: 0.4 };
  assert.equal(judgeTarget(90_000_000, p, w).level, 'below');
  assert.equal(judgeTarget(120_000_000, p, w).level, 'realistic');
  assert.equal(judgeTarget(135_000_000, p, w).level, 'stretch');
  const beyond = judgeTarget(160_000_000, p, w);
  assert.equal(beyond.level, 'beyond');
  assert.match(beyond.detail, /۴۰٪/, 'names the best growth it is compared with');
  assert.equal(judgeTarget(160_000_000, p, { count: 0, median: null, best: null }).level, 'unproven');
  assert.equal(judgeTarget(0, p, w), null);
  assert.equal(judgeTarget(10, { baseline: 0, proposed: null }, w), null, 'no baseline, no verdict');
  for (const t of [90e6, 120e6, 135e6, 160e6]) {
    assert.doesNotMatch(judgeTarget(t, p, w).detail, /فرصت محدود|عجله|تا پایان امروز/, 'no urgency (GR-05)');
  }
});

test('0177: three goals — dependable (the app\'s), likely and ambitious from the store\'s own periods, each with how often it was reached', async () => {
  const { goalOptions } = await import('../src/lib/goal-realism.mjs');
  const p = { baseline: 100_000_000, proposed: 105_000_000 };
  const growths = [-0.1, 0, 0.04, 0.08, 0.12, 0.2, 0.3];          // sorted, as pastWindows returns them
  const o = goalOptions(p, { growths });
  assert.deepEqual(o.map((x) => [x.level, x.target]), [['reliable', 105_000_000], ['likely', 108_000_000], ['stretch', 120_000_000]]);
  assert.match(o[1].evidence, /۴ از ۷ بازه/);
  assert.match(o[2].evidence, /۲ از ۷ بازه/);
  assert.deepEqual(goalOptions(p, { growths: [0.1, 0.2] }).map((x) => x.level), ['reliable'], 'fewer than 3 periods: the dependable one only');
  assert.deepEqual(goalOptions({ baseline: 100_000_000, proposed: 130_000_000 }, { growths }).map((x) => x.level), ['reliable'], 'never below the dependable one');
  assert.deepEqual(goalOptions({ baseline: 0, proposed: null }, { growths }), []);
});
