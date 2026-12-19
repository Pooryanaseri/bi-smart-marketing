import test from 'node:test';
import assert from 'node:assert/strict';
import { tracks } from '../src/lib/coaching.mjs';
import {
  assess,
  learn,
  habitEvidence,
  campaignResult,
  schedule,
  sessionPrompt,
} from '../src/lib/growth-review.ts';
import { coachResponse, counters } from '../src/lib/growth-guidance.ts';
const obs = { asOf: '2026-02-07', amount: 125, profit: 33, reliable: true, reason: '' };
const a = {
  focus: 'orders',
  action: 'تماس',
  unit: 'نفر',
  target: 3,
  done: 3,
  metric: 'goods',
  threshold: 120,
  started: '2026-02-01',
  due: obs.asOf,
  checks: [],
  initial: { ...obs, asOf: '2026-01-31', amount: 100, profit: 30 },
  review: { observation: obs, decision: 'repeat', outcome: 'miss' },
};
const report = {
  complete: true,
  status: 'positive',
  control: 12,
  treated: 10,
  minimum: 10,
  low: 3,
  high: 8,
  profit: 5,
};
const withReview = (overrides) => ({ ...a, review: { ...a.review, ...overrides } });
test('automatic signals cover every growth track', () => {
  assert.deepEqual(new Set(Object.values(counters).map((x) => x[0])), new Set(Object.keys(tracks)));
});
test('whole independent weeks, never old, stale, overlapping or unreliable observations', () => {
  const r = assess(a, obs);
  assert.equal(r.delta, 25);
  assert.equal(r.met, true);
  for (const end of [
    undefined,
    { ...obs, asOf: '2026-02-06' },
    { ...obs, asOf: '2026-02-08' },
    { ...obs, amount: null },
    { ...obs, profit: null },
    { ...obs, reliable: false },
  ])
    assert.equal(assess(a, end).eligible, false);
  assert.equal(assess({ ...a, initial: undefined }, obs).eligible, false);
  assert.equal(assess({ ...a, initial: { ...a.initial, asOf: '2026-01-30' } }, obs).eligible, false);
  assert.equal(assess(a, { ...obs, amount: 110 }).met, false);
  assert.equal(assess(a, { ...obs, profit: 28 }).profitDown, true);
});
test('comparison requires finished measurement, sufficiently large groups and a strictly positive lower bound', () => {
  assert.equal(campaignResult(report).positive, true);
  for (const x of [
    { status: 'pending' },
    { complete: false },
    { status: null },
    { control: 9 },
    { treated: 9 },
    { minimum: null },
    { profit: null },
    { low: null },
    { low: 10 },
  ])
    assert.equal(campaignResult({ ...report, ...x }).valid, false);
  assert.equal(campaignResult({ ...report, low: 0 }).positive, false);
  assert.equal(
    campaignResult({ ...report, status: 'not_positive', low: -5, high: -1, profit: -3 }).positive,
    false,
  );
});
test('personal suggestions need repeated numeric progress even if subjective scoring disagrees, respect stop and guard profit', () => {
  const choose = (rows) => learn(rows, 'orders', 'goods').preferred;
  assert.equal(choose([a, a]).wins, 2);
  for (const x of [
    { ...a, done: 2 },
    { ...a, focus: 'stock' },
    { ...a, metric: 'basket' },
    withReview({ disrupted: 'تعطیلی' }),
    withReview({ decision: 'stop' }),
    withReview({ decision: 'adapt' }),
    withReview({ observation: { ...obs, profit: 20 } }),
    withReview({ campaign: { ...report, control: 2 } }),
    withReview({ observation: undefined }),
    { ...a, due: '2026-03-01' },
    { ...a, action: 'other' },
  ])
    assert.equal(choose([x, a]), undefined);
  const loss = withReview({ observation: { ...obs, profit: 20 } });
  assert.equal(choose([loss, a, a]), undefined);
  assert.equal(learn([loss], 'orders', 'goods').avoid.length, 1);
});
test('sessions are due at fixed boundaries, distinct from counts; confidence and recurring barriers change the prompt', () => {
  const v = { ...a, due: '2026-05-01', checks: [{ day: '2026-02-08', automatic: true }] };
  assert.equal(schedule(v, '2026-02-01').date, '2026-02-08');
  assert.equal(schedule(v, '2026-02-08').kind, 'weekly');
  assert.equal(schedule(v, '2026-03-03').kind, 'monthly');
  assert.equal(schedule({ ...v, checks: [{ day: '2026-03-03', session: {} }] }, '2026-03-04').kind, 'next');
  assert.equal(schedule(v, '2026-05-02').kind, 'final');
  assert.match(sessionPrompt(['time'], 'time', 4), /کوچک/);
  assert.match(sessionPrompt(['time'], 'time', 8), /تکرار/);
  const habit = habitEvidence([...Array(6).fill(v), { ...a, checks: [{ barrier: 'time' }] }])[2];
  assert.deepEqual([habit.hits, habit.total, habit.previous, habit.prior], [0, 6, 1, 1]);
});
test('coaching chat recalls only the provided journal and keeps measured and self-reported results separate', () => {
  const active = { ...a, checks: [{ session: { next: 'سه تماس فردا', confidence: 7 } }] };
  const j = { active, history: [a, a] };
  const ask = (m) => coachResponse(m, j, { assessment: obs }, '2026-02-02');
  assert.match(ask('قرار بعدی'), /سه تماس فردا/);
  assert.match(ask('کدام روش'), /تماس/);
  assert.match(ask('نتیجه برنامه'), /عدد مطلوب حاصل شد/);
});
