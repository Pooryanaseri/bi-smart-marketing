// Migration 0034: weekly sales forecast, seasonality and event effect (PDF §6, §21).
// Rolled-back transactions on the dev database, plus unit tests of the forecasting math.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf } from './helpers.mjs';
import { backtest, forecastSeries, holtDamped, movingAverage, seasonalRatio } from '../src/lib/ml/forecast.mjs';
import { buildForecast } from '../scripts/jobs/forecast-sales.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-00000000a0bc', role: 'authenticated', seller_id: seller });
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const asWorker = async (seller, fn) => {
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB(seller))]);
  await db.query('SET LOCAL ROLE app_worker');
  try { return await fn(); } finally {
    await db.query('SET LOCAL ROLE authenticated');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(seller))]);
  }
};
const week = (asOf, scope, metric, wk, scopeId = null) => q1(
  'SELECT value FROM public.sales_weekly($1::date) WHERE scope = $2 AND metric = $3 AND week_start = $4::date AND scope_id IS NOT DISTINCT FROM $5::uuid',
  [asOf, scope, metric, wk, scopeId]).then((r) => Number(r?.value ?? NaN));
/** an invoice with one item of a product (quantity q at price) on a Tehran day at noon */
async function sale(day, q, price, status = 'completed') {
  const p = await q1('SELECT id, category_id, cost_price FROM public.products ORDER BY sku LIMIT 1');
  const c = (await q1('INSERT INTO public.customers (code) VALUES ($1) RETURNING id', [`SF-${randomUUID().slice(0, 8)}`])).id;
  const inv = (await q1(`INSERT INTO public.invoices (customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
    VALUES ($1, $2, $3, $4::numeric, $4::numeric, $4::numeric * 0.3, ($5::date + time '12:00') AT TIME ZONE 'Asia/Tehran') RETURNING id`,
    [c, `SF-${randomUUID().slice(0, 8)}`, status, q * price, day])).id;
  await db.query(`INSERT INTO public.invoice_items (invoice_id, product_id, quantity, unit_price, cost_price, net_profit)
    VALUES ($1, $2, $3::integer, $4::numeric, $5::numeric, $3::integer * ($4::numeric - $5::numeric))`, [inv, p.id, q, price, p.cost_price]);
  return p;
}

test('weeks start on Saturday; seasons follow the solar calendar', async () => {
  const w = (d) => q1('SELECT app.week_start_sat($1::date)::text AS w', [d]).then((r) => r.w);
  assert.deepEqual([await w('2026-09-26'), await w('2026-10-01'), await w('2026-09-25')], ['2026-09-26', '2026-09-26', '2026-09-19']);
  const s = (d) => q1('SELECT app.persian_season($1::date) AS s', [d]).then((r) => r.s);
  assert.deepEqual([await s('2026-03-20'), await s('2026-03-21'), await s('2026-06-22'), await s('2026-09-23'), await s('2026-12-22')],
    ['winter', 'spring', 'summer', 'autumn', 'winter']);
});

test('weekly history: valid completed invoices only (GR-08), complete weeks only, other sellers never', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const rev0 = await week(SEED_ANCHOR, 'seller', 'revenue', '2026-09-19');
    const units0 = await week(SEED_ANCHOR, 'seller', 'units', '2026-09-19');
    const p = await sale('2026-09-25', 3, 100_000);                  // Friday: the week of Saturday 09-19
    await sale('2026-09-24', 5, 100_000, 'cancelled');
    await sale('2026-09-23', 5, 100_000, 'fraudulent');
    await sale('2026-09-28', 7, 100_000);                            // the current (incomplete) week: not yet
    assert.equal(await week(SEED_ANCHOR, 'seller', 'revenue', '2026-09-19'), rev0 + 300_000);
    assert.equal(await week(SEED_ANCHOR, 'seller', 'units', '2026-09-19'), units0 + 3);
    assert.ok(Number.isNaN(await week(SEED_ANCHOR, 'seller', 'revenue', '2026-09-26')), 'the week of as_of is incomplete');
    const prod = await week(SEED_ANCHOR, 'product', 'units', '2026-09-19', p.id);
    assert.ok(prod >= 3);
    const zero = await q1("SELECT count(*)::int n FROM public.sales_weekly($1::date) WHERE scope = 'seller' AND metric = 'revenue' AND value = 0", [SEED_ANCHOR]);
    assert.ok(zero.n >= 0);
    const weeks = await q1("SELECT count(*)::int n, count(DISTINCT week_start)::int d FROM public.sales_weekly($1::date) WHERE scope = 'seller' AND metric = 'units'", [SEED_ANCHOR]);
    assert.equal(weeks.n, weeks.d, 'one row per week: no gaps or duplicates');
  });
  await asClaims(db, ownerOf(B), async () => {
    const own = await q1("SELECT count(DISTINCT scope_id)::int n FROM public.sales_weekly($1::date) WHERE scope = 'product'", [SEED_ANCHOR]);
    const foreign = await q1(`SELECT count(*)::int n FROM public.sales_weekly($1::date) w
      WHERE w.scope = 'product' AND NOT EXISTS (SELECT 1 FROM public.products p WHERE p.id = w.scope_id)`, [SEED_ANCHOR]);
    assert.ok(own.n > 0);
    assert.equal(foreign.n, 0, 'only the caller\'s products');
  });
});

test('store: worker only, idempotent per day, only the seller\'s own categories and products', async () => {
  for (const role of ['authenticated', 'anon']) {
    for (const f of ['public.store_sales_forecast(jsonb)', 'public.sales_history_for_forecast(date,integer)']) {
      assert.equal((await q1("SELECT has_function_privilege($1, $2, 'EXECUTE') AS x", [role, f])).x, false, `${role} ${f}`);
    }
  }
  const theirs = (await q1('SELECT id FROM public.product_categories WHERE seller_id = $1 LIMIT 1', [B])).id;
  await asClaims(db, ownerOf(A), async () => {
    await asRole(db, 'none', () => db.query('DELETE FROM public.sales_forecasts WHERE seller_id = $1', [A]));
    await asRole(db, 'none', () => db.query('DELETE FROM public.sales_forecast_backtests WHERE seller_id = $1', [A]));
    const r = await asWorker(A, async () => {
      const history = (await db.query("SELECT scope, scope_id, metric, week_start::text, value FROM public.sales_history_for_forecast($1::date, 104)", [SEED_ANCHOR])).rows;
      const doc = buildForecast(history, SEED_ANCHOR);
      const first = (await q1('SELECT public.store_sales_forecast($1::jsonb) AS r', [JSON.stringify(doc)])).r;
      const again = (await q1('SELECT public.store_sales_forecast($1::jsonb) AS r', [JSON.stringify(doc)])).r;
      await expectSqlError(db, 'SELECT public.store_sales_forecast($1::jsonb)', [JSON.stringify({ as_of: '2026-09-01', model_version: 'x',
        backtests: [{ scope: 'category', scope_id: theirs, metric: 'units', method: 'moving_average' }] })], '42501');
      return { first, again, doc };
    });
    assert.equal(r.first.duplicate, false);
    assert.ok(r.first.forecasts > 0 && r.first.backtests > 0);
    assert.equal(r.again.duplicate, true);
    // every scope has exactly one chosen method, and the forecast uses it
    const bad = await q1(`SELECT count(*)::int n FROM (SELECT scope, scope_id, metric, count(*) FILTER (WHERE chosen) c FROM public.sales_forecast_backtests
      WHERE as_of = $1::date GROUP BY 1, 2, 3) x WHERE c <> 1`, [SEED_ANCHOR]);
    assert.equal(bad.n, 0);
    const mismatch = await q1(`SELECT count(*)::int n FROM public.sales_forecasts f JOIN public.sales_forecast_backtests b
      ON b.as_of = f.as_of AND b.scope = f.scope AND b.scope_id IS NOT DISTINCT FROM f.scope_id AND b.metric = f.metric AND b.chosen
      WHERE f.as_of = $1::date AND b.method <> f.method`, [SEED_ANCHOR]);
    assert.equal(mismatch.n, 0);
    const first = await q1("SELECT min(week_start)::text w, max(horizon_weeks) h FROM public.sales_forecasts WHERE as_of = $1::date AND scope = 'seller'", [SEED_ANCHOR]);
    assert.deepEqual([first.w, first.h], ['2026-09-26', 12], 'the first forecast week is the current one');
  });
});

test('live accuracy: an old forecast is compared with what was sold', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const past = '2026-08-06';
    await asWorker(A, async () => {
      const history = (await db.query("SELECT scope, scope_id, metric, week_start::text, value FROM public.sales_history_for_forecast($1::date, 104)", [past])).rows;
      await db.query('SELECT public.store_sales_forecast($1::jsonb)', [JSON.stringify(buildForecast(history, past))]);
    });
    const acc = (await db.query("SELECT * FROM public.sales_forecast_accuracy($1::date) WHERE scope = 'seller' AND metric = 'revenue'", [SEED_ANCHOR])).rows;
    assert.ok(acc.length > 0);
    const h1 = acc.find((a) => a.horizon_weeks === 1);
    const exp = await q1(`SELECT round(sum(abs(f.yhat - w.value)) / nullif(sum(abs(w.value)), 0), 4) wape
      FROM public.sales_forecasts f JOIN public.sales_weekly($1::date, 260) w ON w.scope = 'seller' AND w.metric = 'revenue' AND w.week_start = f.week_start
      WHERE f.as_of = $2::date AND f.scope = 'seller' AND f.metric = 'revenue' AND f.horizon_weeks = 1`, [SEED_ANCHOR, past]);
    assert.equal(Number(h1.wape), Number(exp.wape));
    await asWorker(A, async () => {
      const next = '2026-08-13';
      const history = (await db.query("SELECT scope, scope_id, metric, week_start::text, value FROM public.sales_history_for_forecast($1::date, 104)", [next])).rows;
      await db.query('SELECT public.store_sales_forecast($1::jsonb)', [JSON.stringify(buildForecast(history, next))]);
    });
    const overlap = await q1("SELECT weeks FROM public.sales_forecast_accuracy($1::date) WHERE scope='seller' AND metric='revenue' AND horizon_weeks=2", [SEED_ANCHOR]);
    assert.equal(Number(overlap.weeks), 2);
  });
});

test('restock signal: a forecast above stock is an expected shortfall (dashboard only)', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await asRole(db, 'none', () => db.query('DELETE FROM public.sales_forecasts WHERE seller_id = $1', [A]));
    await asRole(db, 'none', () => db.query('DELETE FROM public.sales_forecast_backtests WHERE seller_id = $1', [A]));
    const p = await q1("SELECT product_id, on_hand FROM public.inventory_intelligence($1::date) ORDER BY sku LIMIT 1", [SEED_ANCHOR]);
    const f = (k, yhat) => ({ scope: 'product', scope_id: p.product_id, metric: 'units', week_start: `2026-10-${String(3 + 7 * k).padStart(2, '0')}`,
      horizon_weeks: k + 1, method: 'moving_average', yhat, lo: 0, hi: yhat * 1.5 });
    await asWorker(A, () => db.query('SELECT public.store_sales_forecast($1::jsonb)', [JSON.stringify({ as_of: SEED_ANCHOR, model_version: 'test',
      backtests: [{ scope: 'product', scope_id: p.product_id, metric: 'units', method: 'moving_average', chosen: true }],
      forecasts: [0, 1, 2, 3].map((k) => f(k, (p.on_hand + 4) / 4)) })]));
    const s = await q1('SELECT * FROM public.forecast_restock_signals($1::date) WHERE product_id = $2', [SEED_ANCHOR, p.product_id]);
    assert.equal(s.signal, 'expected_shortfall');
    assert.equal(Number(s.forecast_units), p.on_hand + 4);
  });
});

test('seasonality: per-category indices average to 1 over covered days; cancelled sales never count', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const rows = (await db.query('SELECT * FROM public.seasonal_profile($1::date)', [SEED_ANCHOR])).rows;
    assert.ok(rows.length > 0);
    for (const c of new Set(rows.map((r) => r.category_id))) {
      const rs = rows.filter((r) => r.category_id === c && Number(r.units) > 0);
      if (!rs.length) continue;
      const w = rs.reduce((s, r) => s + Number(r.season_index) * r.covered_days, 0) / rows.filter((r) => r.category_id === c).reduce((s, r) => s + r.covered_days, 0);
      assert.ok(Math.abs(w - 1) < 0.01, `category ${c}: covered-day-weighted index ${w}`);
    }
    assert.ok(rows.every((r) => ['low', 'medium', 'insufficient'].includes(r.confidence)));
    const before = rows.reduce((s, r) => s + Number(r.units), 0);
    await sale('2026-09-10', 50, 100_000, 'cancelled');
    const afterRows = (await db.query('SELECT * FROM public.seasonal_profile($1::date)', [SEED_ANCHOR])).rows;
    assert.equal(afterRows.reduce((s, r) => s + Number(r.units), 0), before);
  });
});

test('event effect: a past event against its 28 days before; an upcoming one inherits its type\'s mean and says on how many', async () => {
  await asClaims(db, ownerOf(A), async () => {
    // only this test's events count as holidays (the dev calendar may hold real occasions; rolled back)
    await db.query("UPDATE public.events_calendar SET type = 'other' WHERE type = 'holiday'");
    const ev = (await q1("INSERT INTO public.events_calendar (title, event_date, end_date, type) VALUES ('حراج آزمون', '2026-08-10', '2026-08-12', 'holiday') RETURNING id")).id;
    await db.query("INSERT INTO public.events_calendar (title, event_date, type) VALUES ('مناسبت آینده', '2026-11-01', 'holiday')");
    await db.query("INSERT INTO public.events_calendar (title, event_date, type) VALUES ('حراج آینده آزمون', '2026-11-05', 'seasonal')");
    const rows = (await db.query('SELECT * FROM public.event_effect($1::date)', [SEED_ANCHOR])).rows;
    const past = rows.find((r) => r.event_id === ev);
    const exp = await q1(`SELECT (SELECT coalesce(sum(total_amount), 0) FROM public.v_valid_invoices WHERE status = 'completed'
        AND (purchased_at AT TIME ZONE 'Asia/Tehran')::date BETWEEN '2026-08-10' AND '2026-08-12') / 3 AS during,
      (SELECT coalesce(sum(total_amount), 0) FROM public.v_valid_invoices WHERE status = 'completed'
        AND (purchased_at AT TIME ZONE 'Asia/Tehran')::date BETWEEN '2026-07-13' AND '2026-08-09') / 28 AS before`);
    assert.equal(past.status, 'past');
    assert.equal(Number(past.effect), Math.round((Number(exp.during) / Number(exp.before) - 1) * 1000) / 1000);
    const up = rows.find((r) => r.title === 'مناسبت آینده');
    assert.deepEqual([up.status, up.past_events_of_type, Number(up.effect)], ['upcoming', 1, Number(past.effect)]);
    const seasonal = rows.find((r) => r.title === 'حراج آینده آزمون');
    if (!rows.some((r) => r.type === 'seasonal' && r.status === 'past')) {
      assert.deepEqual([seasonal.effect, seasonal.past_events_of_type], [null, 0], 'no past event of its type: no number is claimed');
    }
  });
});

test('methods: moving average, damped trend and the seasonal ratio do what they say', () => {
  assert.deepEqual(movingAverage([1, 2, 3, 4, 5, 6, 7, 8], 2).yhat, [6.5, 6.5]);
  const trend = Array.from({ length: 30 }, (_, i) => 100 + 10 * i);
  const h = holtDamped(trend, 3).yhat;
  assert.ok(h[0] > 380 && h[0] < 420 && h[2] > h[0], `trend continues: ${h}`);
  const season = Array.from({ length: 70 }, (_, i) => 100 + 50 * Math.sin((2 * Math.PI * i) / 52));
  const s = seasonalRatio(season, 4).yhat;
  for (let k = 0; k < 4; k++) assert.ok(Math.abs(s[k] - season[70 + k - 52]) < 3, `week ${k}: ${s[k]} vs ${season[70 + k - 52]}`);
  assert.equal(seasonalRatio(season.slice(0, 50), 4), null, 'needs a year and 8 weeks');
});

test('selection: the backtest picks the seasonal method on a seasonal series; thin history is refused; bands are never negative', () => {
  const season = Array.from({ length: 80 }, (_, i) => 100 + 80 * Math.sin((2 * Math.PI * i) / 52));
  const out = forecastSeries(season, 8);
  assert.equal(out.method, 'seasonal_ratio', out.reason);
  assert.ok(out.backtests.seasonal_ratio.wape < out.backtests.moving_average.wape);
  assert.equal(out.forecast.length, 8);
  assert.ok(out.forecast.every((f) => f.lo >= 0 && f.lo <= f.yhat && f.yhat <= f.hi));
  const thin = forecastSeries([0, 0, 1, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0], 4);
  assert.equal(thin.method, 'none');
  assert.match(thin.reason, /insufficient history/);
  const flat = forecastSeries(Array(30).fill(10), 4);
  assert.equal(flat.method, 'moving_average', 'nothing beats the baseline on a flat series');
  assert.equal(backtest(Array(30).fill(10), 'moving_average').wape, 0);
});

test('a challenger cannot replace the moving average when its most recent origins are worse', () => {
  const values=Array.from({length:108},(_,i)=>120+i+((i*19+3)%13)-6);
  let guarded=0;
  for(let n=80;n<=104;n+=4) {
    const model=forecastSeries(values.slice(0,n),4);
    const baseline=model.backtests.moving_average;
    const trend=model.backtests.holt_damped;
    if(trend.wape<baseline.wape*.98 && trend.recentWape>baseline.recentWape) {
      guarded++;
      assert.notEqual(model.method,'holt_damped');
    }
  }
  assert.ok(guarded>0);
});
