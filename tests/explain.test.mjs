// Numbers in plain words (src/lib/explain.mjs): the owner reads what changed, whether it is good, and why.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { change, explainBooks, explainSales, judge, toman } from '../src/lib/explain.mjs';

test('toman: compact, a minus in words', () => {
  assert.equal(toman(22_900_000), '۲۲٫۹ میلیون تومان');
  assert.equal(toman(850_400), '۸۵۰ هزار تومان');
  assert.equal(toman(900), '۹۰۰ تومان');
  assert.equal(toman(-1_300_000), 'منفی ۱٫۳ میلیون تومان');
  assert.equal(toman(null), '—');
});

test('judge: direction, points for rates, noise is flat', () => {
  assert.equal(change(110, 100), 0.1);
  assert.equal(change(5, 0), null);
  assert.deepEqual(judge(120, 100), { tone: 'good', text: '۲۰٪ بیشتر از دوره قبل؛ خوب است' });
  assert.equal(judge(120, 100, { lowerIsBetter: true }).tone, 'bad');
  assert.equal(judge(102, 100).tone, 'flat');
  assert.deepEqual(judge(0.45, 0.4, { kind: 'ratio' }), { tone: 'good', text: 'بالاتر از دوره قبل (۵ واحد)؛ خوب است' });
  assert.equal(judge(null, 100).tone, 'none');
});

test('sales: how much, better or worse, the main reason, the next step', () => {
  const prev = { revenue: 100_000_000, net_profit: 30_000_000, orders: 100, aov: 1_000_000, customers: 80 };
  const fewer = explainSales({ revenue: 50_000_000, net_profit: 12_000_000, orders: 50, aov: 1_000_000, customers: 40, new_customers: 5 }, prev);
  assert.equal(fewer.tone, 'bad');
  assert.equal(fewer.headline, 'این هفته ۵۰ میلیون تومان فروختید؛ ۵۰٪ کمتر از هفته قبل.');
  assert.match(fewer.reasons[0], /تعداد فاکتورها از ۱۰۰ به ۵۰/);
  assert.match(fewer.reasons.join(' '), /از هر ۱۰۰ هزار تومان فروش ۲۴ هزار تومان سود ماند \(هفته قبل: ۳۰ هزار\)/);
  assert.equal(fewer.link, '/');
  const smaller = explainSales({ revenue: 60_000_000, orders: 100, aov: 600_000 }, prev);
  assert.match(smaller.reasons[0], /میانگین هر فاکتور از ۱ میلیون تومان به ۶۰۰ هزار تومان/);
  assert.equal(smaller.link, '/basket');
  assert.equal(explainSales({ revenue: 101_000_000, orders: 101, aov: 1_000_000 }, prev).tone, 'flat');
  assert.equal(explainSales({ revenue: 0 }, { revenue: 0 }).tone, 'none');
});

test('books: a stock count surplus explained, a loss said as a loss', () => {
  const b = explainBooks({ revenue: 0, cogs: 0, expenses: -1_300_000, net: 1_300_000, adjustments: -1_300_000 });
  assert.equal(b.headline, 'در این بازه ۱٫۳ میلیون تومان سود خالص ماند.');
  assert.match(b.notes.join(' '), /فروشی در دفاتر ثبت نشده/);
  assert.match(b.notes.join(' '), /شمارش انبار ۱٫۳ میلیون تومان کالای بیشتر/);
  assert.equal(explainBooks({ revenue: 10_000_000, cogs: 6_000_000, expenses: 5_000_000, net: -1_000_000 }).headline, 'در این بازه ۱ میلیون تومان زیان شد.');
});
