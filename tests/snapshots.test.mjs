// Migration 0011: nightly analytics snapshots (review F4).
// Rolled-back transactions on the dev database; the job runs as app_worker.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant, ageSalesData } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const DAY = '2026-10-01';
let db;

before(async () => {
  db = client();
  await db.connect();
});
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const refresh = (asOf = DAY, force = false) => asRole(db, 'app_worker', async () =>
  (await db.query('SELECT public.refresh_analytics_snapshots($1::date, $2) AS r', [asOf, force])).rows[0].r);

// Same query the dashboard uses (src/modules/customer-intelligence).
const SNAPSHOT_RFM = `
  SELECT m.*, (cu.marketing_consent AND NOT cu.archived_for_marketing) AS marketing_consent
  FROM public.customer_metrics_daily m
  JOIN public.customers cu ON cu.seller_id = m.seller_id AND cu.id = m.customer_id
  WHERE m.as_of = (SELECT max(as_of) FROM public.customer_metrics_daily WHERE as_of <= $1::date)`;

test('only the worker may build snapshots; tenants may not write them', async () => {
  for (const role of ['authenticated', 'anon']) {
    const r = await q1("SELECT has_function_privilege($1, 'public.refresh_analytics_snapshots(date,boolean)', 'EXECUTE') AS x", [role]);
    assert.equal(r.x, false, role);
  }
  await asClaims(db, ownerOf(A), async () => {
    await expectSqlError(db, 'DELETE FROM public.customer_metrics_daily', [], '42501');
    await expectSqlError(db, 'DELETE FROM public.inventory_metrics_daily', [], '42501');
  });
});

test('snapshot equals the live computation, row for row', async () => {
  // build as the worker, read back as an ordinary member of A
  await db.query('BEGIN');
  try {
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: '00000000-0000-0000-0000-00000000a0b2', role: 'authenticated', seller_id: A })]);
    await db.query('SET LOCAL ROLE app_worker');
    await db.query("SELECT public.refresh_analytics_snapshots($1::date, true)", [DAY]);
    await db.query('SET LOCAL ROLE authenticated');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);
    const live = (await db.query("SELECT customer_id, segment, recency_days, frequency, monetary::text, churn_probability::text, clv::text FROM public.customer_rfm($1) ORDER BY customer_id", [DAY])).rows;
    const snap = (await db.query("SELECT customer_id, segment, recency_days, frequency, monetary::text, churn_probability::text, clv::text FROM public.customer_metrics_daily WHERE as_of = $1 ORDER BY customer_id", [DAY])).rows;
    assert.ok(live.length > 50);
    assert.deepEqual(snap, live);
    const liveInv = (await db.query("SELECT product_id, primary_signal, on_hand, velocity::text, days_of_cover::text FROM public.inventory_intelligence($1) ORDER BY product_id", [DAY])).rows;
    const snapInv = (await db.query("SELECT product_id, primary_signal, on_hand, velocity::text, days_of_cover::text FROM public.inventory_metrics_daily WHERE as_of = $1 ORDER BY product_id", [DAY])).rows;
    assert.deepEqual(snapInv, liveInv);
  } finally {
    await db.query('ROLLBACK');
  }
});

test('idempotent per (seller, day); force recomputes', async () => {
  await asClaims(db, { sub: '00000000-0000-0000-0000-00000000a0b2', role: 'authenticated', seller_id: A }, async () => {
    await ageSalesData(db, A);
    const first = await refresh('2026-09-15');
    const second = await refresh('2026-09-15');
    assert.equal(first.reused, false);
    assert.equal(second.reused, true);
    assert.equal(second.job_run_id, first.job_run_id);
    const forced = await refresh('2026-09-15', true);
    assert.equal(forced.reused, false);
    // app_worker has no table privileges by design; inspect as the database owner
    await asRole(db, 'none', async () => {
      const run = await q1("SELECT attempts, status FROM public.job_runs WHERE seller_id = $1 AND idempotency_key = 'analytics:2026-09-15'", [A]);
      assert.deepEqual(run, { attempts: 2, status: 'succeeded' });
      const n = await q1("SELECT count(*)::int AS n FROM public.customer_metrics_daily WHERE seller_id = $1 AND as_of = '2026-09-15'", [A]);
      assert.equal(n.n, forced.customers, 'force replaces, never duplicates');
    }, 'app_worker');
  }, 'app_worker');
});

test('a job for seller A writes only A, and B cannot read A\'s snapshot', async () => {
  await asClaims(db, { sub: '00000000-0000-0000-0000-00000000a0b2', role: 'authenticated', seller_id: A }, async () => {
    await refresh('2026-09-20');
    await asRole(db, 'none', async () => {
      const r = await q1("SELECT count(DISTINCT seller_id)::int AS sellers, bool_and(seller_id = $1) AS only_a FROM public.customer_metrics_daily WHERE as_of = '2026-09-20'", [A]);
      assert.deepEqual(r, { sellers: 1, only_a: true });
    }, 'app_worker');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(B))]);
    await asRole(db, 'authenticated', async () => {
      assert.equal((await q1("SELECT count(*)::int AS n FROM public.customer_metrics_daily WHERE as_of = '2026-09-20'")).n, 0);
    }, 'app_worker');
  }, 'app_worker');
});

test('consent and names are never stored in the snapshot; an opt-out shows immediately', async () => {
  const cols = (await db.query(`SELECT column_name FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'customer_metrics_daily'`)).rows.map((r) => r.column_name);
  for (const pii of ['full_name', 'first_name', 'last_name', 'phone', 'email', 'marketing_consent']) {
    assert.ok(!cols.includes(pii), `${pii} must not be stored`);
  }
  await db.query('BEGIN');
  try {
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: '00000000-0000-0000-0000-00000000a0b2', role: 'authenticated', seller_id: A })]);
    await db.query('SET LOCAL ROLE app_worker');
    await db.query("SELECT public.refresh_analytics_snapshots($1::date, true)", [DAY]);
    await db.query('SET LOCAL ROLE authenticated');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);
    const { customer_id } = await q1(`${SNAPSHOT_RFM} AND cu.marketing_consent LIMIT 1`, [DAY]);
    await db.query('UPDATE public.customers SET marketing_consent = false WHERE id = $1', [customer_id]);
    const after = (await db.query(SNAPSHOT_RFM, [DAY])).rows.find((r) => r.customer_id === customer_id);
    assert.equal(after.marketing_consent, false);
  } finally {
    await db.query('ROLLBACK');
  }
});

test('retention: snapshots older than 90 days before the new one are pruned', async () => {
  await asClaims(db, { sub: '00000000-0000-0000-0000-00000000a0b2', role: 'authenticated', seller_id: A }, async () => {
    await refresh('2026-06-01');
    const r = await refresh('2026-10-01', true);
    assert.ok(r.pruned_customer_rows > 0);
    await asRole(db, 'none', async () => {
      assert.equal((await q1("SELECT count(*)::int AS n FROM public.customer_metrics_daily WHERE seller_id = $1 AND as_of = '2026-06-01'", [A])).n, 0);
    }, 'app_worker');
  }, 'app_worker');
});

test('the job refuses to run without a seller claim', async () => {
  await asClaims(db, { sub: '00000000-0000-0000-0000-00000000a0b2', role: 'authenticated' }, () =>
    expectSqlError(db, "SELECT public.refresh_analytics_snapshots('2026-10-01')", [], '42501'), 'app_worker');
});
