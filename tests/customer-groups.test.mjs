// Migration 0167: the customer groups' boundaries are the owner's call. Any member previews, only the owner saves; the
// latest snapshot is regrouped at once with the same first-match rule, every customer in one of the five groups, the
// evidence naming the boundaries; another store is untouched. Rolled back on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const FIVE = ['VIP', 'Opportunity', 'New', 'At Risk', 'Churned'];
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const groups = async () => Object.fromEntries((await db.query(`SELECT segment, count(*)::int AS n FROM public.customer_metrics_daily
  WHERE as_of = (SELECT max(as_of) FROM public.customer_metrics_daily) GROUP BY segment`)).rows.map((r) => [r.segment, r.n]));
const sum = (o) => Object.values(o).reduce((a, n) => a + Number(n), 0);

test('a member previews without changing anything; only the owner saves', async () => {
  await asClaims(db, tenant(A), async () => {
    const before = await groups();
    const r = (await q1('SELECT public.customer_groups(30, 60, 8, 1, 20, false) AS r')).r;
    assert.equal(r.saved, false);
    assert.deepEqual(r.now, before);
    assert.equal(sum(r.new), sum(before));
    assert.ok(Object.keys(r.new).every((s) => FIVE.includes(s)), JSON.stringify(r.new));
    assert.deepEqual(await groups(), before);                                  // a preview changes nothing
    await expectSqlError(db, 'SELECT public.customer_groups(30, 60, 8, 1, 20, true)', [], '42501');
  });
});

test('out-of-range boundaries are refused in Persian', async () => {
  await asClaims(db, ownerOf(A), async () => {
    for (const args of [[3, 60, 8, 1, 20], [60, 60, 8, 1, 20], [30, 2000, 8, 1, 20], [30, 60, 1, 1, 20], [30, 60, 8, 0, 20], [30, 60, 8, 1, 80]]) {
      await expectSqlError(db, 'SELECT public.customer_groups($1, $2, $3, $4, $5, true)', args, '22023');
    }
  });
});

test('saved by the owner: settings kept, the groups change at once, evidence names the boundaries, other store untouched', async () => {
  let otherBefore;
  await asClaims(db, ownerOf(B), async () => { otherBefore = await groups(); });
  await asClaims(db, ownerOf(A), async () => {
    const preview = (await q1('SELECT public.customer_groups(30, 60, 8, 1, 20, false) AS r')).r;
    const r = (await q1('SELECT public.customer_groups(30, 60, 8, 1, 20, true) AS r')).r;
    assert.equal(r.saved, true);
    assert.deepEqual(await groups(), preview.new);                             // what the preview said is what happened
    const s = await q1('SELECT r_recent_days, r_at_risk_days, r_churned_days, f_high, new_max_orders, m_high_percentile::float8 AS mp FROM public.analytics_settings');
    assert.deepEqual([s.r_at_risk_days, s.r_churned_days, s.f_high, s.new_max_orders, s.mp], [30, 60, 8, 1, 0.8]);
    assert.ok(s.r_recent_days <= 30);
    const rows = (await db.query(`SELECT segment, recency_days, frequency, lifetime_orders, evidence FROM public.customer_metrics_daily
      WHERE as_of = (SELECT max(as_of) FROM public.customer_metrics_daily)`)).rows;
    for (const x of rows) {
      assert.ok(FIVE.includes(x.segment), x.segment);
      assert.equal(x.evidence.segment.name, x.segment);
      assert.equal(x.evidence.thresholds.r_churned_days, 60);
      if (x.recency_days >= 60) assert.equal(x.segment, 'Churned');
      else if (x.recency_days >= 30) assert.equal(x.segment, 'At Risk');
      else if (x.segment === 'VIP') assert.ok(x.frequency >= 8);
    }
    assert.match(rows[0].evidence.segment.rule, /^R=\d F=\d M=\d → /);
  });
  await asClaims(db, ownerOf(B), async () => { assert.deepEqual(await groups(), otherBefore); });
});
