// lib/effects.mjs: what the last 30 days' actions brought, against this month's goal; measured and not measured kept apart.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { actionEffects } from '../src/lib/effects.mjs';

const none = { count: 0, buyers: 0, net_profit: 0 };

test('measured actions: their extra profit as a share of the goal, the best to repeat and the loser to stop', () => {
  const x = actionEffects({ goal: 20_000_000, messages: none, kinds: [
    { kind: 'birthday', label: 'تبریک تولد', measured: 3, profit: 1_200_000 },
    { kind: 'winback', label: 'پیام بازگشت', measured: 2, profit: 800_000 },
    { kind: 'vip', label: 'پیشنهاد ویژه', measured: 1, profit: -300_000 }] });
  assert.equal(x.pct, 9, '(1.2M + 0.8M - 0.3M) / 20M');
  assert.match(x.headline, /سود اضافه آوردند \(۹٪ هدف این ماه\)/);
  assert.match(x.best, /تبریک تولد/);
  assert.match(x.worst, /پیشنهاد ویژه/);
  assert.equal(x.messages, null);
});

test('personal messages are never called extra profit; nothing done, nothing shown', () => {
  const x = actionEffects({ goal: null, kinds: [], messages: { count: 12, buyers: 3, net_profit: 900_000 } });
  assert.doesNotMatch(x.headline, /آوردند/);
  assert.match(x.messages, /۳ نفر ظرف ۱۴ روز خرید کردند/);
  assert.match(x.messages, /بدون پیام هم می‌آمدند/, 'says it is not measured');
  assert.equal(x.pct, null);
  assert.equal(actionEffects({ goal: 1, kinds: [], messages: none }), null);
});
