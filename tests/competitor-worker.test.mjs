// The competitor worker (scripts/jobs/competitor-checks.mjs): kill switch, fixture adapter, and per-check reporting.
// No database and no network: a fake client records the SQL the worker sends.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { ADAPTERS, crawlerEnabled, runSeller } from '../scripts/jobs/competitor-checks.mjs';

test('the global kill switch is off unless exactly "true"', () => {
  for (const v of [undefined, '', 'false', '1', 'TRUE', 'yes']) assert.equal(crawlerEnabled({ COMPETITOR_CRAWLER_ENABLED: v }), false, String(v));
  assert.equal(crawlerEnabled({ COMPETITOR_CRAWLER_ENABLED: 'true' }), true);
});

test('the fixture adapter reads a local file only', async () => {
  const dir = await mkdtemp(path.join(tmpdir(), 'comp-'));
  const file = path.join(dir, 'prices.json');
  await writeFile(file, JSON.stringify({ 'https://example.test/a': { price: 1200, availability: 'in_stock' }, 'SKU-9': { price: 5, availability: 'weird' } }));
  const env = { COMPETITOR_FIXTURE_FILE: file };
  assert.deepEqual(await ADAPTERS.fixture({ source_url: 'https://example.test/a' }, env), { price: 1200, availability: 'in_stock' });
  assert.deepEqual(await ADAPTERS.fixture({ competitor_product_identifier: 'SKU-9' }, env), { price: 5, availability: 'unknown' });
  await assert.rejects(ADAPTERS.fixture({ source_url: 'https://example.test/none' }, env), /not found/);
  await assert.rejects(ADAPTERS.fixture({ source_url: 'x' }, {}), /COMPETITOR_FIXTURE_FILE/);
  assert.deepEqual(Object.keys(ADAPTERS), ['fixture'], 'no network adapter ships before legal review');
});

test('each claimed check is reported once: success with the price, an unknown source as a failure (no throw)', async () => {
  const sent = [];
  const claimed = [
    { check_id: 'c1', source: 'fixture', source_url: 'u1' },
    { check_id: 'c2', source: 'torob', source_url: 'https://torob.test/x' },
  ];
  const client = { async query(sql, params) {
    sent.push([sql, params]);
    if (sql.includes('claim_competitor_checks')) return { rows: claimed };
    return { rows: [] };
  } };
  const adapters = { fixture: async () => ({ price: 99, availability: 'in_stock' }) };
  const r = await runSeller(client, '00000000-0000-0000-0000-000000000001', { adapters, env: {} });
  assert.deepEqual(r, { claimed: 2, done: 1, failed: 1 });
  const done = sent.filter(([sql]) => sql.includes('complete_competitor_check')).map(([, p]) => p);
  assert.deepEqual(done[0], ['c1', true, 99, 'in_stock', null]);
  assert.deepEqual(done[1].slice(0, 4), ['c2', false, null, null]);
  assert.match(done[1][4], /no adapter .*legal review pending/);
  assert.ok(sent.filter(([sql]) => sql === 'SET LOCAL ROLE app_worker').length >= 3, 'every transaction runs as the worker');
});
