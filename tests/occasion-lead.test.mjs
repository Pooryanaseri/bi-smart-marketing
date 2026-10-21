// Migration 0052: when to start before an occasion, from last year's sales. Rolled back; a 2020 period without seed data.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const day = (s, n) => new Date(Date.parse(`${s}T09:00:00Z`) + n * 86400000).toISOString();

test('the earliest week whose daily revenue rose with 95% confidence is the suggested start; none when flat', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = (await q1('INSERT INTO public.customers (code) VALUES ($1) RETURNING id', [`OC-${randomUUID().slice(0, 6)}`])).id;
    const sale = (at, amount) => db.query(`INSERT INTO public.invoices (customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
      VALUES ($1, $2, 'completed', $3::numeric, $3::numeric, 1000, $4)`, [c, `OC-${randomUUID().slice(0, 8)}`, amount, at]);
    const D = '2020-06-01';
    // a seller with no sales before the window has an empty baseline, not a quiet one: no suggestion (0058)
    for (let k = -14; k < 0; k++) await sale(day(D, k), 300_000 + (k % 3) * 5_000);
    const young = (await q1('SELECT public.occasion_lead_effect($1::date) AS e', [D])).e;
    assert.equal(young.history_before_window, false);
    assert.equal(young.suggested_start_days_before, null);
    await db.query("DELETE FROM public.invoices WHERE customer_id = $1", [c]);
    await sale(day(D, -200), 100_000);   // sales history before the window
    // baseline 100k/day with small noise; the last 14 days before the occasion ~3x
    for (let k = -49; k < 0; k++) await sale(day(D, k), (k >= -14 ? 300_000 : 100_000) + (k % 3) * 5_000);
    const e = (await q1('SELECT public.occasion_lead_effect($1::date) AS e', [D])).e;
    assert.equal(e.suggested_start_days_before, 14, JSON.stringify(e));
    assert.equal(e.windows.week_3.significant, false);
    assert.ok(e.windows.week_2.significant && e.windows.week_1.significant);
    assert.ok(Math.abs(Number(e.windows.week_2.change_pct) - 200) < 15);
    const flat = '2020-03-01';
    for (let k = -49; k < 0; k++) await sale(day(flat, k), 100_000 + (k % 3) * 5_000);
    const f = (await q1('SELECT public.occasion_lead_effect($1::date) AS e', [flat])).e;
    assert.equal(f.suggested_start_days_before, null);
    assert.equal(f.had_sales, true);
    assert.equal((await q1("SELECT public.occasion_lead_effect('2019-01-01'::date) AS e")).e.had_sales, false);
  });
});
