// Migration 0094: thresholds measured from the store's own valid sales, proposed with their evidence, applied only when the
// owner approves; never repeated blindly. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-00000000a0d3', role: 'authenticated', seller_id: seller });
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const claims = (c) => db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(c)]);

/** the night's step as the worker (a clean slate first: CI's nightly run already made proposals), then the owner */
async function calibrate(seller = A, asOf = SEED_ANCHOR, clean = true) {
  if (clean) await asRole(db, 'none', () => db.query('DELETE FROM public.calibration_proposals WHERE seller_id = $1', [seller]));
  await claims(JOB(seller));
  const r = await asRole(db, 'app_worker', async () => (await q1('SELECT public.generate_calibration_proposals($1::date) AS r', [asOf])).r);
  await claims(ownerOf(seller));
  return r;
}
const pending = (kind) => q1("SELECT * FROM public.calibration_proposals WHERE kind = $1 AND status = 'pending'", [kind]);

test('proposals come from the store\'s own repeat purchases and product sales, with the numbers behind them', async () => {
  await asClaims(db, ownerOf(A), async () => {
    assert.deepEqual(await calibrate(), { recency: 'proposed', dead_stock: 'proposed' });
    const r = await pending('recency');
    assert.deepEqual(r.current_values, { r_recent_days: 45, r_at_risk_days: 90, r_churned_days: 180 });
    const v = r.proposed_values, e = r.evidence;
    assert.ok(e.gaps >= 100 && e.customers >= 30, 'enough data');
    assert.deepEqual([v.r_recent_days, v.r_at_risk_days, v.r_churned_days], [Math.max(7, e.p50), Math.max(7, e.p50, e.p80), Math.max(e.p80 + 1, e.p95)]);
    assert.ok(v.r_recent_days <= v.r_at_risk_days && v.r_at_risk_days < v.r_churned_days, 'the settings order holds');
    // the evidence recomputed independently: gaps between a repeat customer's purchase days, valid invoices only
    const check = await q1(`WITH d AS (SELECT DISTINCT customer_id, (purchased_at AT TIME ZONE 'Asia/Tehran')::date AS d FROM public.v_valid_invoices
        WHERE customer_id IS NOT NULL AND purchased_at < ($1::date + 1)::timestamptz AND purchased_at >= ($1::date - 730)::timestamptz),
      g AS (SELECT d - lag(d) OVER (PARTITION BY customer_id ORDER BY d) AS gap FROM d)
      SELECT count(gap)::int AS n, percentile_disc(0.95) WITHIN GROUP (ORDER BY gap) AS p95 FROM g`, [SEED_ANCHOR]);
    assert.deepEqual([e.gaps, e.p95], [check.n, check.p95]);
    assert.equal(r.idempotency_key, `recency:${SEED_ANCHOR}`);
    const d = await pending('dead_stock');
    assert.equal(d.proposed_values.dead_stock_days, Math.min(730, Math.max(7, d.evidence.p95)));
    assert.ok(d.evidence.products >= 10);
  });
});

test('a rerun adds nothing; a smaller store gets nothing until it has enough data', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await calibrate();
    assert.deepEqual(await calibrate(A, SEED_ANCHOR, false), { recency: 'pending', dead_stock: 'pending' });
    assert.equal((await q1('SELECT count(*)::int n FROM public.calibration_proposals')).n, 2);
  });
  await asClaims(db, ownerOf(B), async () => {
    assert.deepEqual(await calibrate(B), { recency: 'not_enough_data', dead_stock: 'not_enough_data' });
  });
});

test('cancelled, fraudulent and invalid invoices are never measured (GR-08)', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await asRole(db, 'none', () => db.query("UPDATE public.invoices SET status = 'cancelled' WHERE seller_id = $1", [A]));
    assert.deepEqual(await calibrate(), { recency: 'not_enough_data', dead_stock: 'not_enough_data' });
  });
});

test('approved: the values are written into the settings and audited; decided once', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await calibrate();
    const r = await pending('recency');
    const out = (await q1('SELECT public.decide_calibration($1, true, NULL) AS r', [r.id])).r;
    assert.equal(out.status, 'approved');
    const s = await q1('SELECT r_recent_days, r_at_risk_days, r_churned_days FROM public.analytics_settings');
    assert.deepEqual(s, r.proposed_values);
    const audited = await asRole(db, 'none', async () => (await q1(`SELECT count(*)::int n FROM public.audit_log WHERE seller_id = $1
      AND entity = 'analytics_settings' AND created_at >= now() - interval '1 minute'`, [A])).n);
    assert.ok(audited >= 1);
    await expectSqlError(db, 'SELECT public.decide_calibration($1, false, $2)', [r.id, 'دیر شد'], 'P0001');
    // the settings now match the data: the next night proposes nothing for recency
    assert.equal((await calibrate(A, SEED_ANCHOR, false)).recency, 'no_change');
  });
});

test('rejected: needs a reason, changes nothing, and is not proposed again for 90 days', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await calibrate();
    const d = await pending('dead_stock');
    await expectSqlError(db, 'SELECT public.decide_calibration($1, false, NULL)', [d.id], 'P0001');
    await db.query('SELECT public.decide_calibration($1, false, $2)', [d.id, 'کالاهای فصلی دیر می‌فروشند']);
    assert.equal((await q1('SELECT count(*)::int n FROM public.analytics_settings WHERE dead_stock_days <> 90')).n, 0);
    const next = new Date(Date.parse(`${SEED_ANCHOR}T00:00:00Z`) + 864e5).toISOString().slice(0, 10);
    assert.equal((await calibrate(A, next, false)).dead_stock, 'rejected_recently');
    assert.equal((await q1("SELECT count(*)::int n FROM public.calibration_proposals WHERE kind = 'dead_stock'")).n, 1);
  });
});

test('the owner set the values meanwhile: the pending proposal is withdrawn', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await calibrate();
    const d = await pending('dead_stock');
    await db.query(`INSERT INTO public.analytics_settings (dead_stock_days) VALUES ($1)
      ON CONFLICT (seller_id) DO UPDATE SET dead_stock_days = EXCLUDED.dead_stock_days`, [d.proposed_values.dead_stock_days]);
    assert.equal((await calibrate(A, SEED_ANCHOR, false)).dead_stock, 'no_change');
    assert.equal((await q1('SELECT status FROM public.calibration_proposals WHERE id = $1', [d.id])).status, 'superseded');
  });
});

test('only the worker measures, only the owner decides; staff reads; another store sees nothing', async () => {
  for (const role of ['authenticated', 'anon']) {
    assert.equal((await q1("SELECT has_function_privilege($1, 'public.generate_calibration_proposals(date)', 'EXECUTE') AS x", [role])).x, false, role);
  }
  await asClaims(db, ownerOf(A), async () => {
    await calibrate();
    const r = await pending('recency');
    await expectSqlError(db, "UPDATE public.calibration_proposals SET status = 'approved'", [], '42501');
    await claims(tenant(A));
    assert.equal((await q1('SELECT count(*)::int n FROM public.calibration_proposals')).n, 2, 'staff sees the proposals');
    await expectSqlError(db, 'SELECT public.decide_calibration($1, true, NULL)', [r.id], '42501');
    await claims(ownerOf(B));
    assert.equal((await q1('SELECT count(*)::int n FROM public.calibration_proposals')).n, 0);
    await expectSqlError(db, 'SELECT public.decide_calibration($1, true, NULL)', [r.id], 'P0002');
  });
});
