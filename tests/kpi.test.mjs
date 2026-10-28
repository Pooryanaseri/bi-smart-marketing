// Migration 0028: KPI framework (PDF §18). Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const kpi = async (days = 30) => (await q1('SELECT public.kpi_summary($1::date, $2) AS k', [SEED_ANCHOR, days])).k;
const SECTIONS = ['customer', 'sales', 'profit', 'inventory', 'suggestions', 'operational'];

test('every KPI is explained: a definition, and a value with evidence or an explicit reason why not', async () => {
  await asClaims(db, tenant(A), async () => {
    const k = await kpi();
    assert.equal(k.as_of, SEED_ANCHOR);
    assert.ok(k.source.includes('GR-08'));
    let available = 0;
    for (const sec of SECTIONS) {
      for (const [name, v] of Object.entries(k[sec])) {
        assert.ok(v.definition, `${sec}.${name} has a definition`);
        if (v.available) { assert.equal(typeof Number(v.value), 'number'); assert.ok(!Number.isNaN(Number(v.value)), `${sec}.${name}`); available++; }
        else { assert.equal(v.value, null); assert.ok(v.reason, `${sec}.${name} says why it is missing`); }
      }
    }
    assert.ok(available >= 20, `${available} KPIs available on the demo data`);
    // the ones the data cannot support are never invented
    for (const [sec, name] of [['profit', 'cac'], ['sales', 'upsell_rate'], ['inventory', 'forecast_error'], ['operational', 'api_error_rate']]) {
      assert.equal(k[sec][name].available, false, `${sec}.${name}`);
    }
  });
});

test('sales and profit agree with the sales report and with an independent computation', async () => {
  await asClaims(db, tenant(A), async () => {
    const k = await kpi();
    const s = (await q1('SELECT public.sales_summary($1::date, 30) AS s', [SEED_ANCHOR])).s.current;
    assert.equal(Number(k.sales.revenue.value), Number(s.revenue));
    assert.equal(Number(k.profit.net_profit.value), Number(s.net_profit));
    assert.equal(k.sales.revenue.evidence.orders, s.orders);
    // second purchase rate over completed valid invoices before the day
    const r = await q1(`SELECT count(*) FILTER (WHERE n >= 2)::numeric / count(*) AS rate FROM (
      SELECT customer_id, count(*) n FROM public.v_valid_invoices WHERE status = 'completed' AND customer_id IS NOT NULL
        AND purchased_at < app.day_start($1::date) GROUP BY customer_id) x`, [SEED_ANCHOR]);
    assert.equal(Number(k.customer.second_purchase_rate.value), Number(Number(r.rate).toFixed(4)));
    // gross margin from the invoice lines
    const g = await q1(`SELECT sum(it.quantity * it.unit_price - coalesce(it.discount_amount, 0)) rev, sum(it.quantity * it.cost_price) cost
      FROM public.invoice_items it JOIN public.v_valid_invoices i ON i.id = it.invoice_id
      WHERE i.status = 'completed' AND i.purchased_at >= app.day_start($1::date - 30) AND i.purchased_at < app.day_start($1::date)`, [SEED_ANCHOR]);
    assert.equal(Number(k.profit.gross_margin.value), Number(((g.rev - g.cost) / g.rev).toFixed(4)));
    // churn rate from the RFM segments
    const c = await q1("SELECT count(*) FILTER (WHERE segment = 'Churned')::numeric / count(*) AS r FROM public.customer_rfm($1::date)", [SEED_ANCHOR]);
    assert.equal(Number(k.customer.churn_rate.value), Number(Number(c.r).toFixed(4)));
    // IPI and prediction coverage from the customers' own history, not the seller-median fallback (0040)
    const own = "NOT (evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean";
    const ipi = await q1(`SELECT round(avg(ipi_days) FILTER (WHERE ${own}), 1) AS a, count(*) FILTER (WHERE ${own}) AS own,
      count(*) FILTER (WHERE NOT (${own})) AS fb, count(*) AS n FROM public.customer_rfm($1::date)`, [SEED_ANCHOR]);
    const flat = Object.assign({}, ...Object.values(k));
    assert.equal(Number(flat.avg_interpurchase_days.value), Number(ipi.a));
    assert.equal(Number(flat.prediction_coverage.value), Number((ipi.own / ipi.n).toFixed(4)));
    assert.equal(Number(flat.prediction_coverage.evidence.seller_median_fallback), Number(ipi.fb));
    assert.ok(Number(ipi.fb) > 0, 'the seed has customers with one purchase');
  });
});

test('GR-08: cancelled, fraudulent and invalid invoices change no KPI; wallet money on an invoice is a cost', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const before = await kpi();
    for (const status of ['cancelled', 'fraudulent', 'invalid']) {
      await db.query(`INSERT INTO public.invoices (order_number, status, subtotal, total_amount, net_profit, purchased_at)
        VALUES ($1, $2, 999999999, 999999999, 999999999, $3::date - 2)`, [`KPI-${status}`, status, SEED_ANCHOR]);
    }
    const after = await kpi();
    for (const sec of ['sales', 'profit', 'customer']) {
      for (const [name, v] of Object.entries(before[sec])) assert.deepEqual(after[sec][name].value, v.value, `${sec}.${name}`);
    }
    // a wallet payment on an invoice of the period lowers net profit and shows as wallet cost
    const c = (await q1('SELECT id FROM public.customers WHERE erased_at IS NULL ORDER BY code LIMIT 1')).id;
    const inv = (await q1(`INSERT INTO public.invoices (customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
      VALUES ($1, 'KPI-W', 'completed', 500000, 500000, 150000, $2::date - 3) RETURNING id`, [c, SEED_ANCHOR])).id;
    const mid = await kpi();
    await db.query('SELECT public.wallet_credit($1, 50000, $2, NULL, $3)', [c, 'آزمون', `test-${randomUUID()}`]);
    await db.query('SELECT public.wallet_debit($1, 20000, $2, $3, $4)', [c, 'خرید', inv, `test-${randomUUID()}`]);
    const w = await kpi();
    assert.equal(Number(w.profit.wallet_cost.value), Number(mid.profit.wallet_cost.value) + 20_000);
    assert.equal(Number(w.profit.net_profit.value), Number(mid.profit.net_profit.value) - 20_000);
  });
});

test('each seller gets only its own KPIs; input is validated; anon cannot call it', async () => {
  const revB = await asClaims(db, ownerOf(B), async () => {
    const k = await kpi();
    const s = (await q1('SELECT public.sales_summary($1::date, 30) AS s', [SEED_ANCHOR])).s.current;
    assert.equal(Number(k.sales.revenue.value), Number(s.revenue));
    await expectSqlError(db, 'SELECT public.kpi_summary($1::date, 0)', [SEED_ANCHOR], '22023');
    return Number(k.sales.revenue.value);
  });
  const revA = await asClaims(db, tenant(A), async () => Number((await kpi()).sales.revenue.value));
  assert.notEqual(revA, revB);
  assert.equal((await q1("SELECT has_function_privilege('anon', 'public.kpi_summary(date,integer,boolean)', 'EXECUTE') AS x")).x, false);
});
