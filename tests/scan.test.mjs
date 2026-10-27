// The free scan: findings counted from the file itself (relative to its last date), nothing stored, nothing forecast.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { scanLines } from '../src/lib/scan.mjs';

const line = (date, invoice, phone, sku, price, qty = 1) => ({ date, invoice, customer: phone ? `مشتری ${phone.slice(-2)}` : null, customerCode: null,
  phone, sku, product: `کالا ${sku}`, quantity: qty, unitPrice: price, discount: 0, cost: null, category: null });

test('regulars who are late, products that stopped selling, the pair bought together, the top customers\' share', () => {
  const L = [];
  // a regular every ~30 days who stopped in July: 88 days late, under 4x (to = 2024-09-30)
  ['2024-04-05', '2024-05-05', '2024-06-04', '2024-07-04'].forEach((d, i) => L.push(line(d, `A${i}`, '09120000001', 'S1', 100000), line(d, `A${i}`, '09120000001', 'S2', 50000)));
  // a regular still coming
  ['2024-07-01', '2024-08-01', '2024-09-01', '2024-09-28'].forEach((d, i) => L.push(line(d, `B${i}`, '09120000002', 'S1', 100000), line(d, `B${i}`, '09120000002', 'S2', 50000)));
  // a one-time buyer; a walk-in; a product last sold in March
  L.push(line('2024-09-30', 'C1', '09120000003', 'S1', 100000), line('2024-03-10', 'D1', null, 'S9', 70000));
  const r = scanLines(L);
  assert.equal(r.orders, 10);
  assert.equal(r.revenue, 8 * 150000 + 100000 + 70000);
  assert.equal(r.customers, 3);
  assert.equal(r.regulars, 2);
  assert.equal(r.leaving.count, 1, 'only the one who stopped');
  assert.equal(r.leaving.examples[0].usual, 30);
  assert.equal(r.leaving.spendYear, 4 * 150000);
  assert.ok(r.stopped.examples.some((p) => p.name === 'کالا S9'));
  assert.deepEqual([r.pair.a, r.pair.b, r.pair.orders], ['کالا S1', 'کالا S2', 8]);
  assert.ok(Math.abs(r.top20Share - 600000 / 1300000) < 1e-9, 'the top 20% (1 of 3 customers)');
  assert.equal(scanLines([]), null);
});
