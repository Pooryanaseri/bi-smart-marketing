// L3: the irresistible offer and the week's content plan — pure builders, no database.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { buildOffer, buildWeekPlan, pickBonus } from '../src/lib/offer.mjs';

const anchor = { id: 'a', name: 'تی‌شرت', price: 390000 };
const companion = { id: 'b', name: 'شلوار', price: 950000, discountPct: 5, unitProfit: 400000, dead: true };

test('price, full price and the extra profit; a cheap bonus is kept and its cost counted', () => {
  const o = buildOffer({ anchor, companion, bonus: { id: 'c', name: 'جوراب', price: 110000, cost: 45000 }, store: 'نگارین', guaranteeDays: 7 });
  assert.equal(o.price, 390000 + 902500);
  assert.equal(o.full, 390000 + 950000 + 110000);
  assert.equal(o.extraProfit, 355000);
  assert.equal(o.ok, true);
  assert.match(o.text, /جوراب هدیه/);
  assert.match(o.text, /ضمانت: تا ۷ روز/);
  assert.doesNotMatch(o.text, /فقط|مهلت|محدود|تمام می‌شود/, 'no fake urgency (GR-05)');
  assert.ok(o.why.some((w) => /پول خوابیده/.test(w)));
});

test('an expensive bonus is dropped; no guarantee unless the owner gives one; no profit, no offer', () => {
  const o = buildOffer({ anchor, companion, bonus: { id: 'c', name: 'کیف', price: 900000, cost: 300000 }, store: 'نگارین' });
  assert.equal(o.bonus, null);
  assert.equal(o.bonusDropped, true);
  assert.doesNotMatch(o.text, /ضمانت/);
  assert.equal(buildOffer({ anchor, companion: { ...companion, unitProfit: -1 }, store: 'x' }).ok, false);
});

test('bonus: in stock, not in the offer, cost within the limit, best price-to-cost', () => {
  const ps = [{ id: 'a', price: 10, cost: 1, onHand: 5 }, { id: 'x', price: 100, cost: 50, onHand: 3 }, { id: 'y', price: 90, cost: 30, onHand: 0 },
    { id: 'z', price: 60, cost: 20, onHand: null }];
  assert.equal(pickBonus(ps, ['a'], 60)?.id, 'z');
  assert.equal(pickBonus(ps, ['a', 'z'], 10), null);
});

test('week plan: only facts that exist, at most 7, one per day', () => {
  const plan = buildWeekPlan({ store: 'نگارین', bestseller: { name: 'شال', buyers: 12 }, newArrivals: [], offerText: 'پیشنهاد', quote: null,
    occasion: { title: 'حراج پاییزه', date: '۱۸ مهر', daysAway: 9 }, giftText: null, favourite: { category: 'شلوار', buyers: 30 } });
  assert.deepEqual(plan.map((p) => p.day), ['شنبه', 'یکشنبه', 'دوشنبه', 'سه‌شنبه']);
  assert.ok(plan.every((p) => p.text && p.why));
  assert.equal(buildWeekPlan({ store: 'x' }).length, 0, 'nothing invented');
});
