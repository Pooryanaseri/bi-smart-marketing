// «چرا این هفته؟»: the split of a week's profit change (src/lib/whyweek.mjs) and its figures (migration 0152).
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { splitChange, whyWeek } from '../src/lib/whyweek.mjs';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, ownerOf, tenant } from './helpers.mjs';

const usual = { orders: 100, revenue: 50_000_000, net_profit: 10_000_000, buyers: 80 };

test('the three parts add up exactly to the change; the biggest drag gets the next step', () => {
  const week = { orders: 80, revenue: 44_000_000, net_profit: 8_000_000, buyers: 60, returning: 50, new: 10 };
  const s = splitChange(week, usual);
  assert.ok(Math.abs(s.orders + s.basket + s.margin - (-2_000_000)) < 1e-3);
  assert.ok(s.orders < 0 && s.basket > 0, 'fewer invoices, each bigger');
  const r = whyWeek({ week, usual, products: { down: [], up: [] } }, 12_000_000);
  assert.equal(r.tone, 'bad');
  assert.equal(r.causes[0].key, 'orders');
  assert.equal(r.next.link, '/');
  assert.match(r.goal, /کمتر از سود لازم/);
  assert.match(r.line, /فاکتور کمتر/);
});

test('margin drag points to the leaks; nothing positive, no split; a good week has no next step', () => {
  const thin = whyWeek({ week: { orders: 100, revenue: 50_000_000, net_profit: 7_000_000 }, usual, products: {} });
  assert.equal(thin.causes[0].key, 'margin');
  assert.equal(thin.next.link, '/leaks');
  assert.equal(splitChange({ orders: 0, revenue: 0, net_profit: 0 }, usual), null);
  assert.equal(whyWeek({ week: { orders: 120, revenue: 60_000_000, net_profit: 12_000_000 }, usual, products: {} }).next, null);
  assert.equal(whyWeek({ week: { orders: 0, revenue: 0, net_profit: 0 }, usual: { orders: 0, revenue: 0, net_profit: 0 }, products: {} }).tone, 'none');
});

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());

test('the figures: the week against the 12 before it, valid invoices only, per store', async () => {
  const d = await asClaims(db, ownerOf(A), async () => (await db.query("SELECT public.week_drivers('2026-10-01') AS d")).rows[0].d);
  const want = await asClaims(db, tenant(A), async () => (await db.query(`SELECT
      count(*) FILTER (WHERE purchased_at >= app.day_start('2026-09-25')) AS w,
      round(coalesce(sum(net_profit) FILTER (WHERE purchased_at < app.day_start('2026-09-25')), 0) / 12) AS u
    FROM public.v_valid_invoices WHERE status = 'completed' AND purchased_at >= app.day_start('2026-07-03') AND purchased_at < app.day_start('2026-10-02')`)).rows[0]);
  assert.equal(Number(d.week.orders), Number(want.w));
  assert.equal(Number(d.usual.net_profit), Number(want.u));
  assert.equal(Number(d.week.buyers), Number(d.week.returning) + Number(d.week.new));
  for (const p of d.products.down) assert.ok(p.change < 0);
  const b = await asClaims(db, tenant(B), async () => [(await db.query("SELECT public.week_drivers('2026-10-01') AS d")).rows[0].d,
    (await db.query("SELECT count(*) AS n FROM public.v_valid_invoices WHERE status = 'completed' AND purchased_at >= app.day_start('2026-09-25') AND purchased_at < app.day_start('2026-10-02') AND seller_id = $1", [A])).rows[0].n]);
  assert.equal(Number(b[1]), 0, 'B sees none of A\'s invoices');
});

test('the morning job reads it as app_worker; Saturday\'s brief carries one line, no customer data', async () => {
  const { digestText } = await import('../scripts/jobs/notify-owner.mjs');
  const { asRole } = await import('./helpers.mjs');
  const JOB = { sub: '00000000-0000-0000-0000-00000000a0c7', role: 'authenticated', seller_id: A };
  const d = await asClaims(db, JOB, async () => asRole(db, 'app_worker', async () => (await db.query("SELECT public.week_drivers('2026-10-01') AS d")).rows[0].d));
  const line = whyWeek(d).line;
  const t = digestText({ brief: { orders: 1, revenue: 100000, net_profit: 30000, calls: 0 } }, 'https://x.ir', line);
  if (line) assert.ok(t.includes(line) && t.indexOf(line) < t.indexOf('بررسی:'));
  assert.ok(!/09\d{9}/.test(t), 'no phone numbers');
});
