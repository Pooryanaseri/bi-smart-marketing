// Migration 0019: sales/net-profit report (PDF §18) and internal benchmark (PDF §16).
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const DAY = 86_400_000;
const TEHRAN_OFFSET = 3.5 * 3_600_000;           // no DST in Iran since 2022
const dayStart = (iso) => Date.parse(`${iso}T00:00:00Z`) - TEHRAN_OFFSET;
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];

test('sales_summary equals an independent computation over valid invoices', async () => {
  await asClaims(db, tenant(A), async () => {
    const s = (await q1('SELECT public.sales_summary($1::date, 30) AS s', [SEED_ANCHOR])).s;
    const all = (await db.query("SELECT customer_id, status, purchased_at, total_amount, net_profit FROM public.v_valid_invoices")).rows;
    const end = dayStart(SEED_ANCHOR), start = end - 30 * DAY;
    const inCur = all.filter((i) => +i.purchased_at >= start && +i.purchased_at < end);
    const done = inCur.filter((i) => i.status === 'completed');
    const sum = (xs, k) => xs.reduce((a, i) => a + Number(i[k]), 0);
    assert.equal(Number(s.current.revenue), sum(done, 'total_amount'));
    assert.equal(Number(s.current.net_profit), sum(done, 'net_profit'));
    assert.equal(s.current.orders, done.length);
    const ret = inCur.filter((i) => i.status === 'returned').length;
    assert.equal(Number(s.current.return_rate ?? 0), done.length + ret ? Number((ret / (done.length + ret)).toFixed(4)) : 0);
    // new = first valid completed purchase inside the period
    const first = new Map();
    for (const i of all.filter((x) => x.status === 'completed' && x.customer_id && +x.purchased_at < end)) {
      first.set(i.customer_id, Math.min(first.get(i.customer_id) ?? Infinity, +i.purchased_at));
    }
    const buyers = new Set(done.filter((i) => i.customer_id).map((i) => i.customer_id));
    assert.equal(s.current.customers, buyers.size);
    assert.equal(s.current.new_customers, [...buyers].filter((c) => first.get(c) >= start).length);
    // repeat purchase rate, lifetime
    const counts = new Map();
    for (const i of all.filter((x) => x.status === 'completed' && x.customer_id && +x.purchased_at < end)) counts.set(i.customer_id, (counts.get(i.customer_id) ?? 0) + 1);
    const rate = [...counts.values()].filter((n) => n >= 2).length / counts.size;
    assert.equal(Number(s.repeat_purchase_rate), Number(rate.toFixed(4)));
    // daily series covers every day and adds up
    assert.equal(s.daily.length, 30);
    assert.equal(s.daily.reduce((a, d) => a + Number(d.revenue), 0), Number(s.current.revenue));
    assert.ok(s.definitions.source.includes('GR-08'));
  });
});

test('GR-08: a cancelled or fraudulent invoice changes nothing in the report', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const before = (await q1('SELECT public.sales_summary($1::date, 30) AS s', [SEED_ANCHOR])).s.current;
    for (const status of ['cancelled', 'fraudulent', 'invalid']) {
      await db.query(`INSERT INTO public.invoices (order_number, status, subtotal, total_amount, net_profit, purchased_at)
        VALUES ($1, $2, 999999999, 999999999, 999999999, $3::date - 2)`, [`BAD-${status}`, status, SEED_ANCHOR]);
    }
    const after = (await q1('SELECT public.sales_summary($1::date, 30) AS s', [SEED_ANCHOR])).s.current;
    assert.deepEqual(after, before);
  });
});

test('each seller sees only its own sales', async () => {
  await asClaims(db, ownerOf(B), async () => {
    const s = (await q1('SELECT public.sales_summary($1::date, 30) AS s', [SEED_ANCHOR])).s;
    const own = (await q1(`SELECT coalesce(sum(total_amount), 0) AS r FROM public.v_valid_invoices
      WHERE status = 'completed' AND purchased_at >= app.day_start($1::date - 30) AND purchased_at < app.day_start($1::date)`, [SEED_ANCHOR])).r;
    assert.equal(Number(s.current.revenue), Number(own));
    const leaked = await asRole(db, 'none', () => q1(`SELECT count(*)::int n FROM public.invoices WHERE seller_id = $1`, [A]));
    assert.ok(leaked.n > 0, 'precondition: A has invoices that B must not see');
  });
});

/** Adds `n` active sellers of an industry with one completed invoice each (inside the open transaction). */
async function addSellers(n, industry, city) {
  const ids = [];
  for (let i = 0; i < n; i++) {
    const id = randomUUID();
    ids.push(id);
    await db.query("INSERT INTO public.sellers (id, name, status, industry, city, region) VALUES ($1, $2, 'active', $3, $4, $4)", [id, `بنچمارک ${i}`, industry, city]);
    await db.query(`INSERT INTO public.invoices (seller_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
      VALUES ($1, 'BM-1', 'completed', $2, $2, 0, $3::date - 3)`, [id, 2_800_000 * (i + 1), SEED_ANCHOR]);
  }
  return ids;
}
const refresh = () => asRole(db, 'app_worker', async () =>
  (await q1('SELECT public.refresh_market_stats($1::date, 28) AS r', [SEED_ANCHOR])).r, 'none');
const mine = () => asRole(db, 'authenticated', async () => {
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
  return (await q1('SELECT public.my_benchmark($1::date) AS b', [SEED_ANCHOR])).b;
}, 'none');

test('benchmark: a group of fewer than 5 sellers is never visible, not even its size', async () => {
  await db.query('BEGIN');
  try {
    await addSellers(3, 'پوشاک', 'تهران');                      // with negarin: 4 sellers
    await refresh();
    const b = await mine();
    // 0105: the store's own figures are there; no group of its trade (fewer than 5), not even a count
    assert.equal(b.reason, 'not_enough_sellers');
    assert.equal(b.min_sellers, 5);
    assert.ok(!b.groups.some((g) => g.grouping !== 'all'), 'no trade group');
    assert.ok(b.mine.invoices >= 0 && !('peers' in b));
    const visible = await asRole(db, 'authenticated', async () => {
      await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
      return (await q1('SELECT count(*)::int n FROM public.market_stats')).n;
    }, 'none');
    // only the all-stores group can be visible here (it has 5 stores with arian); none of the trade groups
    const trade = await asRole(db, 'authenticated', async () => {
      await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
      return (await q1("SELECT count(*)::int n FROM public.market_stats WHERE grouping <> 'all'")).n;
    }, 'none');
    assert.equal(trade, 0);
    assert.ok(visible <= 1);
  } finally {
    await db.query('ROLLBACK');
  }
});

test('benchmark: with 5 sellers the aggregates appear, without any seller identity', async () => {
  await db.query('BEGIN');
  try {
    await addSellers(4, 'پوشاک', 'تهران');                      // with negarin: 5 sellers
    const r1 = await refresh();
    const r2 = await refresh();
    assert.equal(r2.groups, r1.groups, 'idempotent per day');
    const b = await mine();
    assert.equal(b.available, true);
    const ind = b.groups.find((g) => g.grouping === 'industry');
    assert.equal(ind.sellers, 5);
    assert.ok('repeat_rate' in ind && 'discount_share' in ind && 'repeat_rate' in b.mine, '0105 measures');
    assert.ok(b.groups.some((g) => g.grouping === 'all'), 'the all-stores group');
    // average daily sales = mean over the 5 sellers of (28-day revenue / 28)
    const revenues = await asRole(db, 'none', async () => (await db.query(`
      SELECT coalesce(sum(i.total_amount), 0) AS r FROM public.sellers s
      LEFT JOIN public.v_valid_invoices i ON i.seller_id = s.id AND i.status = 'completed'
        AND i.purchased_at >= app.day_start($1::date - 28) AND i.purchased_at < app.day_start($1::date)
      WHERE s.industry = 'پوشاک' AND s.status = 'active' GROUP BY s.id`, [SEED_ANCHOR])).rows.map((x) => Number(x.r)));
    assert.equal(revenues.length, 5);
    assert.equal(Number(ind.average_daily_sales), Math.round(revenues.reduce((a, x) => a + x, 0) / 5 / 28));
    const text = JSON.stringify(b.groups);
    assert.ok(!text.includes(A) && !text.includes('بنچمارک'), 'no seller id or name');
    const cols = (await db.query("SELECT column_name FROM information_schema.columns WHERE table_name = 'market_stats'")).rows.map((x) => x.column_name);
    assert.ok(!cols.includes('seller_id'));
  } finally {
    await db.query('ROLLBACK');
  }
});

test('only the nightly job builds the benchmark; tenants cannot write it', async () => {
  for (const role of ['authenticated', 'anon']) {
    assert.equal((await q1("SELECT has_function_privilege($1, 'public.refresh_market_stats(date,integer)', 'EXECUTE') AS x", [role])).x, false);
  }
  await asClaims(db, ownerOf(A), () => expectSqlError(db,
    "INSERT INTO public.market_stats (grouping, industry, active_seller_count, average_daily_sales, average_weekly_sales, average_invoice_count, period_start, period_end) VALUES ('industry', 'x', 9, 1, 1, 1, '2026-01-01', '2026-01-02')", [], '42501'));
});
