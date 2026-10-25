// Migration 0122: a nightly snapshot is reused while it matches the sales; after a late change (an edited or
// imported invoice) the same call computes it again instead of leaving the pages to compute live all day.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { ageSalesData, client } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());

test('analytics and basket snapshots: reused while current, rebuilt after an invoice changed', async () => {
  await db.query('BEGIN');
  try {
    const call = async (fn) => {
      await db.query('SET LOCAL ROLE app_worker');
      await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: '00000000-0000-0000-0000-00000000a0b9', role: 'authenticated', seller_id: A })]);
      const r = (await db.query(`SELECT public.${fn}('2026-09-15'::date) AS r`)).rows[0].r;
      await db.query('RESET ROLE');
      return r;
    };
    await ageSalesData(db, A, 'none');
    // a fresh date: the first call computes, the second reuses
    await db.query("DELETE FROM public.job_runs WHERE seller_id = $1 AND idempotency_key IN ('analytics:2026-09-15', 'market_basket:2026-09-15')", [A]);
    for (const fn of ['refresh_analytics_snapshots', 'refresh_product_affinity_rules']) {
      assert.equal((await call(fn)).reused, false, fn);
      assert.equal((await call(fn)).reused, true, fn);
    }
    // an older invoice is edited now: both are computed again under the same key
    await db.query("UPDATE public.invoices SET updated_at = now() WHERE id = (SELECT id FROM public.invoices WHERE seller_id = $1 AND purchased_at < '2026-09-01' ORDER BY purchased_at DESC LIMIT 1)", [A]);
    for (const fn of ['refresh_analytics_snapshots', 'refresh_product_affinity_rules']) assert.equal((await call(fn)).reused, false, fn);
    assert.equal(Number((await db.query("SELECT count(*) FROM public.job_runs WHERE seller_id = $1 AND idempotency_key IN ('analytics:2026-09-15', 'market_basket:2026-09-15')", [A])).rows[0].count), 2);
  } finally { await db.query('ROLLBACK'); }
});
