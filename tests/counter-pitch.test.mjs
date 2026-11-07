// lib/counter-pitch.mjs: the customer's own reason to give their number, only from what is on in the store (GR-05).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { counterPitch, phoneShareLine } from '../src/lib/counter-pitch.mjs';

test('only what the store has on is said; the SMS is always «if you want»; nothing on, nothing said', () => {
  const both = counterPitch({ loyalty: true, toman_per_point: 10000, point_value_toman: 100, receipt: true });
  assert.equal(both.say, 'شماره همراهتان را بفرمایید تا امتیاز این خرید برایتان ثبت شود و اگر خواستید رسیدش پیامک شود.');
  assert.deepEqual(both.benefits.length, 2);
  assert.match(both.benefits[0], /هر ۱۰٬۰۰۰ تومان خرید یک امتیاز، و هر امتیاز ۱۰۰ تومان/);
  assert.equal(counterPitch({ loyalty: false, toman_per_point: 1, point_value_toman: 1, receipt: true }).say, 'شماره همراهتان را بفرمایید تا اگر خواستید رسیدش پیامک شود.');
  assert.doesNotMatch(counterPitch({ loyalty: true, toman_per_point: 5000, point_value_toman: 0, receipt: false }).benefits[0], /تومان در خریدهای بعد/, 'no money promised when a point is worth nothing');
  assert.deepEqual(counterPitch({ loyalty: false, toman_per_point: 1, point_value_toman: 1, receipt: false }), { say: null, benefits: [] });
  for (const b of both.benefits.concat(both.say)) assert.doesNotMatch(b, /فقط امروز|فرصت|عجله|محدود/, 'no urgency (GR-05)');
});

test('the share of sales with a customer, said plainly; nothing when there were no sales', () => {
  assert.equal(phoneShareLine(0, 0), null);
  assert.match(phoneShareLine(12, 40), /۳۰٪ فروش‌های ۳۰ روز اخیر با شماره مشتری ثبت شده \(۱۲ از ۴۰\)؛ بقیه/);
  assert.doesNotMatch(phoneShareLine(30, 40), /بقیه/);
});
