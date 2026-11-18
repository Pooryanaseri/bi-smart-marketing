import test from 'node:test';
import assert from 'node:assert/strict';
import { getMetricContract, getMetricsByOwner, METRIC_CONTRACTS } from '../src/modules/analytics/metric-contracts.ts';

test('metric contract identifiers are unique and every contract has an explicit owner and source', () => {
  const ids = METRIC_CONTRACTS.map((metric) => metric.id);
  assert.equal(new Set(ids).size, ids.length);
  for (const metric of METRIC_CONTRACTS) {
    assert.ok(metric.id.trim());
    assert.ok(metric.owner.trim());
    assert.ok(metric.source.trim());
    assert.ok(metric.scope.trim());
    assert.ok(Array.isArray(metric.consumers));
  }
});

test('analytical and accounting net profit remain distinct until reconciled', () => {
  const analytical = getMetricContract('sales.net_profit.operational');
  const accounting = getMetricContract('accounting.net_profit');
  assert.ok(analytical);
  assert.ok(accounting);
  assert.notEqual(analytical.id, accounting.id);
  assert.notEqual(analytical.source, accounting.source);
  assert.equal(analytical.status, 'reconciliation-required');
  assert.equal(accounting.owner, 'accounting');
});

test('domain lookup returns only metrics owned by the requested domain', () => {
  const metrics = getMetricsByOwner('inventory');
  assert.ok(metrics.length > 0);
  assert.ok(metrics.every((metric) => metric.owner === 'inventory'));
  assert.deepEqual(getMetricsByOwner('not-a-domain'), []);
});


test('RFM REST adapter keeps the requested date, filter, ordering and pagination in the module boundary', async () => {
  const { getCustomerRfmPage } = await import('../src/modules/customer-intelligence/index.ts');
  let call;
  const expected = [{ customer_id: 'c1', segment: 'VIP' }];
  const db = { query: async (sql, params) => { call = { sql, params }; return { rows: expected }; } };
  const rows = await getCustomerRfmPage(db, '2026-11-17', 'VIP', 25, 50);
  assert.deepEqual(rows, expected);
  assert.match(call.sql, /public\.customer_rfm_fast\(\$1::date\)/);
  assert.match(call.sql, /ORDER BY customer_code LIMIT \$3 OFFSET \$4/);
  assert.deepEqual(call.params, ['2026-11-17', 'VIP', 25, 50]);
});

test('inventory REST adapters preserve each route query and exact as_of date', async () => {
  const { getInventoryApiRows } = await import('../src/modules/inventory/index.ts');
  const cases = [
    ['all', /SELECT \* FROM public\.inventory_intelligence\(\$1::date\) ORDER BY sku/],
    ['dead-stock', /WHERE is_dead_stock ORDER BY sku/],
    ['restock-alerts', /WHERE needs_restock ORDER BY sku/],
    ['velocity', /WHERE true ORDER BY velocity DESC NULLS LAST, sku/],
  ];
  for (const [view, expectedSql] of cases) {
    let call;
    const expected = [{ product_id: 'p1' }];
    const db = { query: async (sql, params) => { call = { sql, params }; return { rows: expected }; } };
    assert.deepEqual(await getInventoryApiRows(db, '2026-11-17', view), expected);
    assert.match(call.sql, expectedSql);
    assert.deepEqual(call.params, ['2026-11-17']);
  }
});
