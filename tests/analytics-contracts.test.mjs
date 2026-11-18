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
