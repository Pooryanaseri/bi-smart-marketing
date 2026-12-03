import test from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { getSalesSummary, getWeeklySalesComparison } from '../src/modules/profitability/index.ts';
import { asClaims, client, ownerOf } from './helpers.mjs';

test('home weekly figures match the full sales report for both weeks and empty periods', async () => {
  const db = client();
  await db.connect();
  try {
    for (const seller of ['negarin', 'arian']) {
      await asClaims(db, ownerOf(seedUuid('seller:' + seller)), async () => {
        for (const asOf of [SEED_ANCHOR, '2000-01-01']) {
          const weekly = await getWeeklySalesComparison(db, asOf);
          const full = await getSalesSummary(db, asOf, 7);
          for (const period of ['current', 'previous']) {
            for (const [field, value] of Object.entries(weekly[period])) {
              assert.equal(value, full[period][field], [seller, asOf, period, field].join(' '));
            }
          }
        }
      });
    }
  } finally { await db.end(); }
});
