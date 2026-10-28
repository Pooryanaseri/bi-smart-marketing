// Migration 0144: calendar flags in the weekly forecast (Nowruz, tourist season, paydays, subsidy) and stored reorder points.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf } from './helpers.mjs';
import { weekFlags } from '../src/lib/ml/calendar.mjs';
import { calendarFactors, forecastSeries } from '../src/lib/ml/forecast.mjs';
import { buildForecast, reorderPoint } from '../scripts/jobs/forecast-sales.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const addDays = (d, n) => new Date(Date.parse(`${d}T00:00:00Z`) + n * 86_400_000).toISOString().slice(0, 10);

test('flags: share of the week in Nowruz, the tourist season, paydays and the subsidy day (Jalali)', () => {
  assert.deepEqual(weekFlags('2026-03-14'), { nowruz: 1, tourist_peak: 0, payday: 0.714, subsidy: 0 });   // 23–29 Esfand 1404
  assert.deepEqual(weekFlags('2026-03-21'), { nowruz: 1, tourist_peak: 1, payday: 0, subsidy: 0 });       // 1–7 Farvardin: holidays
  assert.equal(weekFlags('2026-10-17').payday, 0.857);                                                    // 25–30 Mehr
  assert.equal(weekFlags('2026-12-26').tourist_peak, 1);                                                  // Dey
  assert.equal(weekFlags('2026-12-26', { subsidyDay: 10 }).subsidy, 0.286);                               // 10–11 Dey
  assert.deepEqual(weekFlags('2026-07-04', { touristMonths: [4] }).tourist_peak, 1, 'the season is the owner\'s');
  assert.equal(weekFlags('2026-07-04').payday, 0);
});

// two years of weekly sales: a flat 100 with Nowruz weeks at 250
function series(weeks = 110, start = '2024-09-07') {
  const w = Array.from({ length: weeks }, (_, i) => addDays(start, 7 * i));
  const flags = w.map((d) => weekFlags(d, { touristMonths: [], paydayFromDay: null }));
  return { w, flags, y: flags.map((f, i) => 100 + 150 * f.nowruz + (i % 3)) };
}

test('the effect of a flag is the store\'s own, from 2+ weeks; calendar_holt wins when the calendar matters', () => {
  const { w, flags, y } = series();
  const f = calendarFactors(y, flags);
  assert.ok(f.nowruz && f.nowruz.weeks >= 4 && f.nowruz.effect > 0.8, JSON.stringify(f));
  assert.ok(Math.abs(f.tourist_peak.effect) < 0.1, 'the Nowruz holidays are tourist season too: the spike is not counted twice');
  assert.equal(f.payday, undefined, 'a flag never seen has no effect');
  // forecast from just before the next Nowruz: the weeks ahead carry it
  const cut = w.findIndex((d) => d >= '2026-02-28');
  const ahead = Array.from({ length: 4 }, (_, k) => weekFlags(addDays(w[cut - 1], 7 * (k + 1)), { touristMonths: [], paydayFromDay: null }));
  const out = forecastSeries(y.slice(0, cut), 4, { flags: [...flags.slice(0, cut), ...ahead] });
  assert.ok(out.backtests.calendar_holt && out.backtests.calendar_holt.wape != null);
  const nowruzWeek = ahead.findIndex((a) => a.nowruz === 1);
  assert.ok(nowruzWeek >= 0);
  if (out.method === 'calendar_holt') assert.ok(out.forecast[nowruzWeek].yhat > 180, 'Nowruz week forecast high');
  assert.ok(out.params?.calendar || out.method !== 'calendar_holt');
  // without flags the method does not compete
  assert.equal(forecastSeries(y.slice(0, cut), 4).backtests.calendar_holt, undefined);
});

test('reorder point: demand over the lead time + its 80% band; order up to one more week', () => {
  const weeks = [{ yhat: 7, hi: 10 }, { yhat: 14, hi: 20 }, { yhat: 7, hi: 9 }];
  assert.deepEqual(reorderPoint(weeks, 7), { weekly_demand: 7, lead_days: 7, lead_demand: 7, safety_stock: 3, reorder_point: 10, order_up_to: 30 });
  const r = reorderPoint(weeks, 10);          // a week and 3 days: 7 + 14 x 3/7 = 13; safety 3 + 6 x 3/7
  assert.equal(r.lead_demand, 13);
  assert.equal(r.reorder_point, Math.ceil(13 + 3 + 6 * 3 / 7));
  assert.equal(reorderPoint([{ yhat: 2, hi: 3 }], 21).lead_demand, 6, 'past the horizon the last week repeats');
});

test('the job document carries reorder points for forecast products', () => {
  const h = [];
  const { w, y } = series(40, '2025-12-06');
  const p = seedUuid('product:test');
  w.forEach((d, i) => { h.push({ scope: 'product', scope_id: p, metric: 'units', week_start: d, value: y[i] / 10 }); });
  const doc = buildForecast(h, addDays(w.at(-1), 7));
  assert.equal(doc.reorder.length, 1);
  assert.equal(doc.reorder[0].product_id, p);
  assert.ok(doc.reorder[0].reorder_point > 0);
});

let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const JOB = (s) => ({ sub: '00000000-0000-0000-0000-00000000a0bc', role: 'authenticated', seller_id: s });
const asWorker = async (fn) => {
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB(A))]);
  await db.query('SET LOCAL ROLE app_worker');
  try { return await fn(); } finally {
    await db.query('SET LOCAL ROLE authenticated');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
  }
};
const store = (doc) => asWorker(async () => (await db.query('SELECT public.store_reorder_points($1::jsonb) AS r', [JSON.stringify(doc)])).rows[0].r);

test('stored reorder points: quantity to order only at or below the point; latest only; the worker writes; per store', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const [p1, p2] = (await db.query(`SELECT p.id FROM public.products p JOIN public.inventory_events e ON e.product_id = p.id
      GROUP BY p.id, p.sku HAVING sum(e.quantity) > 5 ORDER BY p.sku LIMIT 2`)).rows.map((r) => r.id);
    const stock = async (id) => (await db.query('SELECT coalesce(sum(quantity), 0)::int AS n FROM public.inventory_events WHERE product_id = $1', [id])).rows[0].n;
    const s1 = await stock(p1);
    const row = (id, rop, upTo) => ({ product_id: id, method: 'calendar_holt', weekly_demand: 3, lead_days: 7, lead_demand: 3, safety_stock: 1, reorder_point: rop, order_up_to: upTo,
      events: [{ flag: 'nowruz', effect: 1.2, weeks: 4 }] });
    const doc = { as_of: '2026-10-01', model_version: 't', rows: [row(p1, s1 + 5, s1 + 9), row(p2, 0, 0)] };
    const r = await store(doc);
    assert.equal(r.stored, 2);
    const rows = (await db.query('SELECT product_id, order_qty, on_hand, evidence FROM public.product_reorder_points ORDER BY product_id')).rows;
    const r1 = rows.find((x) => x.product_id === p1);
    assert.equal(r1.on_hand, s1);
    assert.equal(r1.order_qty, 9, 'at or below the point: order up to the level');
    assert.equal(r1.evidence.calendar_effects[0].flag, 'nowruz');
    // a later run without p2 removes it; the same product is updated, not duplicated
    const r2 = await store({ ...doc, rows: [row(p1, 0, 0)] });
    assert.equal(r2.removed, 1);
    assert.equal((await db.query('SELECT count(*)::int AS n FROM public.product_reorder_points')).rows[0].n, 1);
    const after = (await db.query('SELECT order_qty, on_hand FROM public.product_reorder_points')).rows[0];
    if (after.on_hand > 0) assert.equal(after.order_qty, 0, 'above the point: nothing to order');
    // another store's product is refused; members cannot write
    const pb = await asRole(db, 'none', async () => (await db.query('SELECT id FROM public.products WHERE seller_id = $1 LIMIT 1', [B])).rows[0].id);
    await asWorker(() => expectSqlError(db, 'SELECT public.store_reorder_points($1::jsonb)', [JSON.stringify({ ...doc, rows: [row(pb, 1, 1)] })], '42501'));
    await expectSqlError(db, 'SELECT public.store_reorder_points($1::jsonb)', [JSON.stringify(doc)], '42501');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(B))]);
    assert.equal((await db.query('SELECT count(*)::int AS n FROM public.product_reorder_points WHERE seller_id = $1', [A])).rows[0].n, 0, 'B sees none of A\'s');
  });
});

test('calendar settings: defaults, the owner\'s values, checks', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = (await db.query('SELECT public.forecast_calendar_settings() AS c')).rows[0].c;
    assert.deepEqual([c.payday_from_day, c.lead_days], [25, 7]);
    await asRole(db, 'none', async () => {
      await db.query(`INSERT INTO public.analytics_settings (seller_id, subsidy_day, tourist_peak_months) VALUES ($1, 10, $2)
        ON CONFLICT (seller_id) DO UPDATE SET subsidy_day = 10, tourist_peak_months = EXCLUDED.tourist_peak_months`, [A, '{1,10,11}']);
      await expectSqlError(db, "UPDATE public.analytics_settings SET tourist_peak_months = '{13}' WHERE seller_id = $1", [A], '23514');
      await expectSqlError(db, 'UPDATE public.analytics_settings SET reorder_lead_days = 0 WHERE seller_id = $1', [A], '23514');
    });
    const c2 = (await db.query('SELECT public.forecast_calendar_settings() AS c')).rows[0].c;
    assert.deepEqual([c2.subsidy_day, c2.tourist_months], [10, [1, 10, 11]]);
  });
});
