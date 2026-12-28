// «ساعت‌های شلوغ»: the grid arithmetic (src/lib/heatmap.mjs) and the SQL (migration 0151).
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { heatmap } from '../src/lib/heatmap.mjs';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, ownerOf, tenant } from './helpers.mjs';

test('per week, levels from the busiest cell, best and quiet slots inside the open hours', () => {
  const h = heatmap({ weeks: 2, cells: [
    { day: 0, hour: 10, invoices: 2, revenue: 200, net_profit: 80 },
    { day: 0, hour: 12, invoices: 4, revenue: 400, net_profit: 40 },
    { day: 3, hour: 11, invoices: 2, revenue: 100, net_profit: 20 },
  ] });
  assert.deepEqual(h.hours, [10, 11, 12]);
  assert.equal(h.grid.length, 7);
  assert.equal(h.grid[0][0].profit, 40);
  assert.equal(h.grid[0][0].level, 4);
  assert.equal(h.grid[0][2].level, 2);
  assert.equal(h.grid[1][0].level, 0);
  assert.deepEqual(h.best.map((c) => [c.day, c.hour]), [[0, 10], [0, 12], [3, 11]]);
  assert.ok(h.quiet.every((c) => c.day === 0 || c.day === 3), 'only days the store sells on');
  assert.equal(h.quiet[0].profit, 0);
  assert.equal(heatmap({ weeks: 1, cells: [] }).hours.length, 0);
});

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());

test('Tehran day and hour, valid invoices only, per store', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const before = (await db.query("SELECT public.sales_heatmap('2030-01-10', 30) AS h")).rows[0].h;
    await asRole(db, 'none', async () => {
      // 2030-01-04 is a Friday; 20:30 UTC = 00:00 Saturday in Tehran
      for (const [n, st] of [['HM-1', 'completed'], ['HM-2', 'cancelled']]) {
        await db.query(`INSERT INTO public.invoices (seller_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
          VALUES ($1, $2, $3, 100, 100, 30, '2030-01-04 20:30+00')`, [A, n, st]);
      }
    }, 'authenticated');
    const h = (await db.query("SELECT public.sales_heatmap('2030-01-10', 30) AS h")).rows[0].h;
    const c = h.cells.find((x) => x.day === 0 && x.hour === 0);
    const was = before.cells.find((x) => x.day === 0 && x.hour === 0);
    assert.equal(c.invoices - (was?.invoices ?? 0), 1, 'the cancelled invoice is left out');
    assert.equal(Number(c.net_profit) - Number(was?.net_profit ?? 0), 30);
  });
  await asClaims(db, tenant(B), async () => {
    const h = (await db.query("SELECT public.sales_heatmap('2030-01-10', 30) AS h")).rows[0].h;
    assert.ok(!h.cells.some((x) => x.day === 0 && x.hour === 0 && Number(x.net_profit) === 30), 'B does not see A\'s sale');
  });
});

test('a busy loss-making hour is not treated as an empty hour', () => {
  const h=heatmap({weeks:1,cells:[
    {day:0,hour:17,invoices:18,revenue:2000000,net_profit:-10000},
    {day:0,hour:18,invoices:1,revenue:500000,net_profit:20000},
  ]});
  assert.equal(h.quiet[0].hour,18);
  assert.deepEqual(h.best.map(x=>x.hour),[18]);
  assert.equal(h.grid[0][0].invoices,18);
});
