import test from 'node:test';
import assert from 'node:assert/strict';
import { tracks } from '../src/lib/coaching.mjs';
import {
  assess,
  reviewAdvice,
  followupDate,
  learn,
  habitEvidence,
  campaignResult,
  schedule,
  sessionPrompt,
} from '../src/lib/growth-review.ts';
import { coachResponse, counters } from '../src/lib/growth-guidance.ts';
const obs = { asOf: '2026-02-07', amount: 125, profit: 33, reliable: true, reason: '' };
const a = {
  period: 'week',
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
  review: { observation: obs, decision: 'repeat', outcome: 'met', extraCost: 0 },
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
const earlier = {
  ...a,
  started: '2026-01-18',
  due: '2026-01-24',
  initial: { ...a.initial, asOf: '2026-01-17' },
  review: { ...a.review, observation: { ...obs, asOf: '2026-01-24' } },
};
test('personal suggestions need repeated comparable progress, respect stop and guard profit', () => {
  const choose = (rows) => learn(rows, 'orders', 'goods').preferred;
  assert.equal(choose([a, earlier]).wins, 2);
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
    assert.equal(choose([x, earlier]), undefined);
  const loss = withReview({ observation: { ...obs, profit: 20 } });
  assert.equal(choose([loss, earlier]), undefined);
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
  const j = { active, history: [a, earlier] };
  const ask = (m) => coachResponse(m, j, { assessment: obs }, '2026-02-02');
  assert.match(ask('قرار بعدی'), /سه تماس فردا/);
  assert.match(ask('کدام روش'), /تماس/);
  assert.match(ask('نتیجه برنامه'), /عدد مطلوب حاصل شد/);
});

test('different approaches with the same counter, dose, period or target must not be pooled', () => {
  const first = { ...a, counter: 'contacts', tactic: 'پیگیری پس از خرید' };
  const prev = { ...earlier, counter: 'contacts', tactic: first.tactic };
  const choose = (x) => learn([first, x], 'orders', 'goods').preferred;
  assert.equal(choose(prev).tactic, first.tactic);
  for (const other of [
    { tactic: undefined },
    { tactic: 'تماس برای تمدید' },
    { period: 'month' },
    { threshold: 112 },
    { target: 2, done: 2 },
  ])
    assert.equal(choose({ ...prev, ...other }), undefined);
  assert.equal(choose(first), undefined);
  assert.equal(learn([a, a], 'orders', 'goods').excluded, 1);
  assert.equal(
    learn(
      [
        { ...first, tactic: undefined },
        { ...prev, tactic: undefined },
      ],
      'orders',
      'goods',
    ).preferred,
    undefined,
  );
  const withCampaign = (x) => ({ ...x, review: { ...x.review, campaign: { ...report, id: 'a' } } });
  assert.equal(learn([withCampaign(first), withCampaign(prev)], 'orders', 'goods').preferred, undefined);
});
test('late edits, invalid dates and missing costs cannot silently promote a tactic', () => {
  for (const observed of [
    { revisedStart: { amount: 41, profit: 20 } },
    { profit: NaN },
    { amount: Infinity },
    { asOf: '2026-02-31' },
  ])
    assert.equal(assess(a, { ...obs, ...observed }).eligible, false);
  assert.equal(reviewAdvice(a, { ...a.review, extraCost: undefined }).kind, 'cost');
  assert.equal(reviewAdvice(a, { ...a.review, extraCost: 3 }).kind, 'unchanged');
  const v = reviewAdvice(a, { ...a.review, extraCost: 4 });
  assert.equal(v.kind, 'loss');
  assert.equal(v.change, -1);
  assert.equal(reviewAdvice(a, { ...a.review, extraCost: 0 }).kind, 'promising');
  assert.equal(campaignResult({ ...report, control: NaN }).valid, false);
  assert.equal(campaignResult({ ...report, profit: 9 }).positive, false);
});
test('a recent miss, conflict, missing cost, or incomplete execution overrides two earlier wins', () => {
  const recent = {
    ...a,
    started: '2026-02-15',
    due: '2026-02-21',
    initial: { ...a.initial, asOf: '2026-02-14' },
    review: { ...a.review, observation: { ...obs, asOf: '2026-02-21' } },
  };
  for (const x of [
    { outcome: 'miss' },
    { outcome: 'partial' },
    { extraCost: 10 },
    { extraCost: undefined },
    { disrupted: 'تعطیل' },
    { decision: 'stop' },
    { observation: { ...recent.review.observation, amount: 110 } },
  ]) {
    const latest = { ...recent, review: { ...recent.review, ...x } };
    assert.equal(learn([latest, a, earlier], 'orders', 'goods').preferred, undefined);
  }
  assert.equal(learn([{ ...recent, done: 2 }, a, earlier], 'orders', 'goods').preferred, undefined);
  assert.equal(reviewAdvice(a, { ...a.review, outcome: 'miss' }).conflict, true);
});
test('followup date is bounded by the plan and survives routine checks, missed steps change the next question', () => {
  const due = followupDate(a.started, a.due, '3');
  assert.equal(due, '2026-02-04');
  assert.throws(() => followupDate(a.started, a.due, '7'));
  assert.throws(() => followupDate(a.started, a.due, '-1'));
  const plan = { ...a, checks: [{ day: '2026-02-03' }, { day: a.started, session: { due } }] };
  assert.equal(schedule(plan, '2026-02-03').date, due);
  assert.equal(schedule(plan, '2026-02-04').kind, 'appointment');
  assert.equal(schedule(plan, a.due).kind, 'final');
  assert.notEqual(sessionPrompt([], 'none', 8, 'done'), sessionPrompt([], 'none', 8, 'blocked'));
});
