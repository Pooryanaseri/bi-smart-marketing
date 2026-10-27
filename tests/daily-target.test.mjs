// Migration 0133: «هدف امروز» — today's sales target from the month's fixed costs and the margin the store keeps.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const M = ['2026-09-23', '2026-10-22'];
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const target = async (day = '2026-10-01') => (await db.query('SELECT public.daily_target($1, $2, $3) AS r', [...M, day])).rows[0].r;

test('without fixed costs there is no target; with them, target = what is missing / margin / days left', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query('SELECT public.set_fixed_costs(NULL)');
    const none = await target();
    if (none.basis === 'none') assert.equal(none.target_today, null);
    await db.query('SELECT public.set_fixed_costs(60000000)');
    const t = await target();
    assert.equal(t.basis, 'owner');
    assert.ok(t.margin > 0 && t.margin < 1);
    const expected = Math.round(Math.max(60000000 - Number(t.month_profit_before_today), 0) / Number(t.margin) / t.days_left / 1000) * 1000;
    assert.ok(Math.abs(Number(t.target_today) - expected) <= 1000, `${t.target_today} vs ${expected}`);
    // costs already covered: the day the month turned profitable, nothing missing
    await db.query('SELECT public.set_fixed_costs(1000)');
    const c = await target();
    assert.equal(Number(c.still_needed), 0);
    assert.ok(c.covered_on, 'a day');
    await expectSqlError(db, "SELECT public.daily_target('2026-10-22', '2026-09-23', '2026-10-01')", [], '22023');
  });
});

test('only the owner sets fixed costs', async () => {
  await asClaims(db, tenant(A), () => expectSqlError(db, 'SELECT public.set_fixed_costs(1)', [], '42501'));
});
