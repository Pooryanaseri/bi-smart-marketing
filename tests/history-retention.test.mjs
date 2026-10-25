// Migration 0126: the per-day outputs stay bounded with hundreds of stores, and what is still read survives:
// the last 14 days, one day a week for 90 days (longer while an evaluation can reach it), the day each campaign's
// uplift cells read, and the forecasts the accuracy report uses. Rolled back on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, expectSqlError, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const WORKER = { sub: '00000000-0000-0000-0000-00000000a0da', role: 'authenticated', seller_id: A };
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const day = (d, n) => new Date(Date.parse(`${d}T00:00:00Z`) + n * 864e5).toISOString().slice(0, 10);
const AS_OF = '2026-10-21';   // a Wednesday

/** As the database owner (setup inside the rolled-back transaction), then back to the worker. */
async function setup(fn) { await db.query('RESET ROLE'); try { return await fn(); } finally { await db.query('SET LOCAL ROLE app_worker'); } }
const read = (sql, params) => setup(async () => (await db.query(sql, params)).rows);

test('predictions: 14 days, then the last day of each week for max(90, horizon + 35) days, and every campaign day', async () => {
  await asClaims(db, WORKER, async () => {
    let campaignDay;
    await setup(async () => {
      const cust = (await db.query('SELECT id FROM public.customers WHERE seller_id = $1 AND erased_at IS NULL LIMIT 1', [A])).rows[0].id;
      await db.query('DELETE FROM public.ml_predictions WHERE seller_id = $1', [A]);
      // 200 days of daily scores for two models (horizons 30 and 90)
      await db.query(`INSERT INTO public.ml_predictions (seller_id, model_key, model_version, source, customer_id, as_of, horizon_days, probability, explanation)
        SELECT $1, m.k, 'test', 'rule_fallback', $2, $3::date - g, m.h, 0.5, '{}'::jsonb
        FROM generate_series(0, 199) g, (VALUES ('next_purchase_30d', 30), ('churn_logreg', 90)) m(k, h)`, [A, cust, AS_OF]);
      // a campaign started on a Tuesday 150 days ago (no weekly snapshot that old is otherwise kept)
      campaignDay = day(AS_OF, -150);
      await db.query("UPDATE public.campaigns SET starts_at = ($2::date + time '10:00') AT TIME ZONE 'Asia/Tehran' WHERE id = (SELECT id FROM public.campaigns WHERE seller_id = $1 LIMIT 1)", [A, campaignDay]);
    });
    // the day each campaign's uplift cells read: the latest churn score on or before its start
    const campaignDays = (await read(`SELECT DISTINCT (SELECT max(p.as_of) FROM public.ml_predictions p WHERE p.seller_id = c.seller_id
        AND p.model_key = 'churn_logreg' AND p.as_of <= (c.starts_at AT TIME ZONE 'Asia/Tehran')::date)::text AS d
      FROM public.campaigns c WHERE c.seller_id = $1 AND c.starts_at IS NOT NULL`, [A])).map((x) => x.d).filter(Boolean);
    assert.ok(campaignDays.includes(campaignDay));
    const r = (await db.query('SELECT public.purge_history($1::date) AS r', [AS_OF])).rows[0].r;
    assert.ok(Number(r.ml_predictions) > 300, JSON.stringify(r));
    const kept = async (k) => (await read('SELECT as_of::text AS d FROM public.ml_predictions WHERE seller_id = $1 AND model_key = $2 ORDER BY as_of DESC', [A, k])).map((x) => x.d);
    for (const [k, h] of [['next_purchase_30d', 30], ['churn_logreg', 90]]) {
      const days = await kept(k);
      // every day of the last 14
      for (let i = 0; i <= 14; i++) assert.ok(days.includes(day(AS_OF, -i)), `${k} ${day(AS_OF, -i)}`);
      // older: only Sundays (the last day of an ISO week) within the reach, and for churn the campaign's day
      for (const d of days.filter((x) => x < day(AS_OF, -14))) {
        const sunday = new Date(`${d}T00:00:00Z`).getUTCDay() === 0;
        const reach = d >= day(AS_OF, -Math.max(90, h + 35));
        assert.ok((sunday && reach) || (k === 'churn_logreg' && campaignDays.includes(d)), `${k} kept ${d}`);
      }
      // the evaluation still finds the snapshot it needs (the latest one whose horizon is over)
      assert.ok(days.some((d) => d <= day(AS_OF, -h) && d >= day(AS_OF, -h - 7)), `${k} evaluable`);
    }
    for (const d of campaignDays) assert.ok((await kept('churn_logreg')).includes(d), `the uplift cells still read ${d}`);
    assert.ok(!(await kept('next_purchase_30d')).includes(campaignDay));
    // a second run the same day removes nothing more
    assert.equal(Number((await db.query('SELECT public.purge_history($1::date) AS r', [AS_OF])).rows[0].r.ml_predictions), 0);
  }, 'app_worker');
});

test('forecasts: older than 14 days a whole weekly run for 90 days, else only what the accuracy report reads', async () => {
  await asClaims(db, WORKER, async () => {
    await setup(async () => {
      await db.query('DELETE FROM public.sales_forecasts WHERE seller_id = $1', [A]);
      // every day for 60 days, a forecast of the next 4 weeks (week starts on Saturdays)
      await db.query(`INSERT INTO public.sales_forecasts (seller_id, as_of, scope, metric, week_start, horizon_weeks, method, yhat, lo, hi, model_version)
        SELECT $1, d, 'seller', 'revenue', ws, w + 1, 'moving_average', 1, 0, 2, 'test'
        FROM generate_series(0, 59) g, LATERAL (SELECT $2::date - g AS d) x,
             LATERAL (SELECT x.d + ((6 - extract(dow FROM x.d)::int + 7) % 7) + 7 * w AS ws, w FROM generate_series(0, 3) w) y`, [A, AS_OF]);
    });
    const used = () => read(`SELECT DISTINCT ON (week_start) week_start::text AS w, as_of::text AS d FROM public.sales_forecasts
      WHERE seller_id = $2 AND week_start + 7 <= $1::date AND as_of < week_start + 7 ORDER BY week_start, as_of DESC`, [AS_OF, A]);
    const before_ = await used();
    const r = (await db.query('SELECT public.purge_history($1::date) AS r', [AS_OF])).rows[0].r;
    assert.ok(Number(r.sales_forecasts) > 50, JSON.stringify(r));
    assert.deepEqual(await used(), before_, 'the accuracy report reads the same forecasts');
    // older than 14 days: only the last run of each week is whole
    const runs = await read(`SELECT as_of::text AS d, count(*)::int AS n FROM public.sales_forecasts WHERE seller_id = $1 GROUP BY 1`, [A]);
    for (const x of runs.filter((x) => x.d < day(AS_OF, -14) && x.n === 4)) assert.equal(new Date(`${x.d}T00:00:00Z`).getUTCDay(), 0, `whole run ${x.d}`);
    // the latest forecast is whole
    assert.equal(Number((await read('SELECT count(*) AS n FROM public.sales_forecasts WHERE seller_id = $2 AND as_of = $1::date', [AS_OF, A]))[0].n), 4);
  }, 'app_worker');
});

test('customer snapshots: every day of the last 14, then the last day of each week', async () => {
  await asClaims(db, WORKER, async () => {
    const latest = await setup(async () => {
      const d = (await db.query('SELECT max(as_of)::text AS d FROM public.customer_metrics_daily WHERE seller_id = $1', [A])).rows[0].d;
      // the same snapshot on each of the 60 days before it
      await db.query(`INSERT INTO public.customer_metrics_daily SELECT (jsonb_populate_record(m, jsonb_build_object('as_of', m.as_of - g))).*
        FROM public.customer_metrics_daily m, generate_series(1, 60) g WHERE m.seller_id = $1 AND m.as_of = $2::date`, [A, d]);
      return d;
    });
    const r = (await db.query('SELECT public.purge_history($1::date) AS r', [latest])).rows[0].r;
    assert.ok(Number(r.customer_metrics_daily) > 0, JSON.stringify(r));
    const days = (await read('SELECT DISTINCT as_of::text AS d FROM public.customer_metrics_daily WHERE seller_id = $1', [A])).map((x) => x.d);
    for (let i = 0; i <= 14; i++) assert.ok(days.includes(day(latest, -i)), day(latest, -i));
    for (const d of days.filter((x) => x < day(latest, -14))) assert.equal(new Date(`${d}T00:00:00Z`).getUTCDay(), 0, `kept ${d}`);
    assert.ok(days.filter((x) => x < day(latest, -14)).length >= 6, 'one a week is kept');
  }, 'app_worker');
});

test('only the worker runs it, for its own store', async () => {
  await asClaims(db, tenant(A), () => expectSqlError(db, "SELECT public.purge_history('2026-10-21')", [], '42501'));
});
