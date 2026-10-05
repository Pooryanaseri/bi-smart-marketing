// /seed must be idempotent: running it again never creates duplicates.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { buildDataset, seed } from '../scripts/seed.mjs';
import { client } from './helpers.mjs';

const TABLES = ['sellers', 'product_categories', 'products', 'customers', 'invoices', 'invoice_items', 'inventory_events'];
let db;

async function counts() {
  const out = {};
  for (const t of TABLES) out[t] = (await db.query(`SELECT count(*)::int AS n FROM public.${t}`)).rows[0].n;
  return out;
}

before(async () => {
  db = client();
  await db.connect();
});
after(() => db.end());

test('dataset is deterministic', () => {
  assert.deepEqual(buildDataset(), buildDataset());
});

test('seeding twice yields identical row counts matching the dataset', async () => {
  const ds = buildDataset();
  await seed(db, ds);
  const first = await counts();
  await seed(db, ds);
  const second = await counts();
  assert.deepEqual(second, first);
  for (const t of TABLES) assert.equal(first[t], ds[t].length, t);
});
