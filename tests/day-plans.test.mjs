// Migration 0145: «برنامه امروز» — the owner's one-tap approval of the day's no-money actions, recorded.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const today = new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Tehran' }).format(new Date());
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const rec = (items, expected = 100) => db.query('SELECT public.record_day_plan($1::date, 500000, $2, $3::jsonb)', [today, expected, JSON.stringify(items)]);

test('owner records the day\'s plan; a second approval the same day adds to it; one row per day', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await rec([{ kind: 'suggestion', id: 'x', title: 'پیام', expected: 100 }]);
    await rec([{ kind: 'calls', title: 'تماس', expected: 300 }], 300);
    const rows = (await db.query('SELECT needed, expected, items, approved_by FROM public.day_plans WHERE day = $1::date', [today])).rows;
    assert.equal(rows.length, 1);
    assert.equal(Number(rows[0].expected), 400);
    assert.equal(rows[0].items.length, 2);
    assert.equal(Number(rows[0].needed), 500000);
    assert.ok(rows[0].approved_by);
    await expectSqlError(db, "SELECT public.record_day_plan('2020-01-01', 1, 1, '[]')", [], '22023');
    await expectSqlError(db, 'SELECT public.record_day_plan($1::date, 1, 1, \'{"a":1}\')', [today], '22023');
    await expectSqlError(db, "INSERT INTO public.day_plans (seller_id, day) VALUES ($1, '2026-01-01')", [A], '42501');
  });
});

test('staff cannot approve the plan; another store sees nothing of it', async () => {
  await asClaims(db, tenant(A), () => expectSqlError(db, 'SELECT public.record_day_plan($1::date, 1, 1, \'[]\')', [today], '42501'));
  await asClaims(db, ownerOf(A), async () => {
    await rec([]);
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(B))]);
    assert.equal((await db.query('SELECT count(*)::int AS n FROM public.day_plans WHERE seller_id = $1', [A])).rows[0].n, 0);
  });
});

test('repeat daily approval skips the work after the plan is recorded in its tenant transaction', async () => {
  const { approveDayOnce } = await import('../src/modules/dayplan/approval.ts');
  await asClaims(db, ownerOf(A), async () => {
    let calls = 0;
    const save = async () => { calls++; await rec([{kind: 'calls', title: 'تماس', expected: 100}]); };
    await approveDayOnce(db, today, save);
    await approveDayOnce(db, today, save);
    assert.equal(calls, 1);
  });
});
