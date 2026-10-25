// Operations scripts (docs/operations.md): the guards that keep a drill or a load test off production, and the
// pure parts of their reports.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { percentiles, report, rng, scratchOnly, storeRows } from '../scripts/load-test.mjs';
import { countDiffs, targetProblem } from '../scripts/restore-check.mjs';

test('load test: only a scratch database; the same seed builds the same store', () => {
  assert.equal(scratchOnly('postgres://u:p@db.example.ir:5432/shop'), false);
  assert.equal(scratchOnly('postgres://u:p@localhost/bi_load'), true);
  assert.equal(scratchOnly('not a url'), false);
  const a = storeRows(3, { months: 2, ordersPerMonth: 20, products: 10, customers: 30 });
  const b = storeRows(3, { months: 2, ordersPerMonth: 20, products: 10, customers: 30 });
  assert.deepEqual(a, b);
  assert.equal(a.invoices.length, 40);
  assert.ok(a.invoices.every((i) => i.items.length >= 1 && new Set(i.items.map((x) => x.sku)).size === i.items.length));
  assert.ok(a.customers.every((c) => /^09\d{9}$/.test(c.phone)));
  const r = rng(1); const xs = Array.from({ length: 1000 }, r);
  assert.ok(xs.every((x) => x >= 0 && x < 1));
});

test('percentiles and the report', () => {
  assert.deepEqual(percentiles([5, 1, 3, 2, 4]), { n: 5, p50: 3, p95: 5, max: 5 });
  assert.deepEqual(percentiles([]), { n: 0, p50: 0, p95: 0, max: 0 });
  const md = report({ stores: [{ store: 1, invoices: 10, seconds: 1.25 }], jobs: [{ job: 'job:a', seconds: 2, ok: true, tail: '' }, { job: 'job:b', seconds: 1, ok: false, tail: 'x | y' }],
    http: [{ page: '/', n: 10, p50: 100, p95: 300, max: 500, errors: 0 }] });
  assert.match(md, /چرخه شبانه: 3 ثانیه/);
  assert.match(md, /خطا: x \/ y/);
  assert.match(md, /\| \/ \| 10 \| 100 \| 300 \| 500 \| 0 \|/);
});

test('restore drill: never into the source or a non-scratch database; differing tables are named', () => {
  const src = 'postgres://u:p@db.example.ir:5432/shop';
  assert.match(targetProblem(src, 'postgres://u:p@db.example.ir:5432/shop'), /restore, test/);
  assert.match(targetProblem('postgres://u:p@h/restore_a', 'postgres://u:p@h:5432/restore_a'), /is the source/);
  assert.equal(targetProblem(src, 'postgres://u:p@localhost/shop_restore_test'), null);
  assert.deepEqual(countDiffs({ a: 1, b: 2, c: 3 }, { a: 1, b: 5 }), [{ table: 'b', source: 2, restored: 5 }, { table: 'c', source: 3, restored: null }]);
});
