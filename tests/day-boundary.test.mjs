// Migration 0013: an analysis day follows the business calendar (Asia/Tehran).
// Purchases placed either side of 00:00 Tehran on the as_of date must land on
// the correct side of the cut-off. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const AS_OF = '2026-10-02';
let db;

before(async () => {
  db = client();
  await db.connect();
});
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];

test('day_start is 00:00 Tehran, i.e. 20:30 UTC the evening before', async () => {
  const r = await q1("SELECT (app.day_start('2026-10-01') AT TIME ZONE 'UTC')::text AS utc, app.business_tz() AS tz");
  assert.deepEqual(r, { utc: '2026-09-30 20:30:00', tz: 'Asia/Tehran' });
});

test('a purchase at 23:30 Tehran counts for the day; one at 00:30 the next day does not', async () => {
  await asClaims(db, tenant(A), async () => {
    // a customer whose last purchase is long ago, so the new ones decide recency
    const { customer_id: cust } = await q1(
      `SELECT customer_id FROM public.customer_rfm($1) WHERE recency_days > 200 ORDER BY customer_id LIMIT 1`, [AS_OF]);
    const { id: product } = await q1("SELECT id FROM public.products WHERE sku = 'NG-P01'");
    const buy = async (n, at) => {
      const inv = (await q1(`INSERT INTO public.invoices (customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
        VALUES ($1, $2, 'completed', 690000, 690000, 310000, $3::timestamptz) RETURNING id`, [cust, `TZ-${n}`, at])).id;
      await db.query(`INSERT INTO public.invoice_items (invoice_id, product_id, quantity, unit_price, cost_price, net_profit)
        VALUES ($1, $2, 1, 690000, 380000, 310000)`, [inv, product]);
    };
    const before = await q1("SELECT units_sold_window FROM public.inventory_intelligence($1) WHERE sku = 'NG-P01'", [AS_OF]);

    await buy(1, '2026-10-01 23:30:00+03:30');   // inside 1 Oct (Tehran)  = 20:00 UTC
    await buy(2, '2026-10-02 00:30:00+03:30');   // already 2 Oct (Tehran) = 21:00 UTC on 1 Oct

    const r = await q1('SELECT recency_days, last_purchase_at, expected_next_purchase::text AS next FROM public.customer_rfm($1) WHERE customer_id = $2', [AS_OF, cust]);
    // Under the old UTC rule both purchases were "before 2 Oct 00:00 UTC" and the
    // 00:30 one would have been the last purchase.
    assert.equal(new Date(r.last_purchase_at).toISOString(), '2026-10-01T20:00:00.000Z');
    assert.equal(r.recency_days, 0, 'bought on the last day of the analysed period');
    const after = await q1("SELECT units_sold_window FROM public.inventory_intelligence($1) WHERE sku = 'NG-P01'", [AS_OF]);
    assert.equal(after.units_sold_window - before.units_sold_window, 1, 'only the 23:30 purchase is in the window');
  });
});

test('expected next purchase is a Tehran calendar date (purchase at 01:00 Tehran)', async () => {
  await asClaims(db, tenant(A), async () => {
    const { customer_id: cust } = await q1(
      "SELECT customer_id FROM public.customer_rfm('2026-10-01') WHERE ipi_days IS NOT NULL AND recency_days > 30 ORDER BY customer_id LIMIT 1");
    // 30 Sep 01:00 Tehran = 29 Sep 21:30 UTC: the two calendars disagree on the date
    await q1(`INSERT INTO public.invoices (customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
      VALUES ($1, 'TZ-NEXT', 'completed', 690000, 690000, 310000, '2026-09-30 01:00:00+03:30') RETURNING id`, [cust]);
    const r = await q1(`SELECT expected_next_purchase::text AS next,
        ((last_purchase_at AT TIME ZONE 'Asia/Tehran')::date + ceil(ipi_days)::int)::text AS tehran,
        ((last_purchase_at AT TIME ZONE 'UTC')::date + ceil(ipi_days)::int)::text AS utc
      FROM public.customer_rfm('2026-10-01') WHERE customer_id = $1`, [cust]);
    assert.notEqual(r.tehran, r.utc, 'the test purchase must sit across the two calendars');
    assert.equal(r.next, r.tehran);
  });
});

test('campaign measurement uses the same business-day cut-off', async () => {
  const src = await q1("SELECT prosrc FROM pg_proc WHERE oid = 'app.measure_campaign_at(uuid,date)'::regprocedure");
  assert.match(src.prosrc, /app\.day_start\(p_as_of\)/);
  assert.doesNotMatch(src.prosrc, /AT TIME ZONE 'UTC'/);
});
