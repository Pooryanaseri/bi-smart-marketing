// Migration 0158: goal_plan keeps the levers for 30 minutes per store, role and date; the same answer either way, and
// nobody else can read or write a store's cache.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin'), B = seedUuid('seller:arian');
const AS_OF = '2026-10-01';
const PERIOD = JSON.stringify([{ horizon: 1, start: '2026-09-23', end: '2026-10-22' }]);
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const plan = async () => (await db.query('SELECT public.goal_plan($1::date, $2::jsonb) AS r', [AS_OF, PERIOD])).rows[0].r;

test('the same plan from the cache as computed; kept per role; members cannot write it', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const first = await plan();
    const rows = (await db.query('SELECT role, as_of::text FROM public.goal_levers_cache')).rows;
    assert.deepEqual(rows, [{ role: 'owner', as_of: AS_OF }]);
    assert.deepEqual(await plan(), first, 'from the cache: the same');
    const fresh = (await db.query('SELECT public.goal_levers($1::date) AS l', [AS_OF])).rows[0].l;
    assert.deepEqual((await db.query('SELECT levers FROM public.goal_levers_cache')).rows[0].levers, fresh, 'what is kept is what goal_levers gives');
  });
  await asClaims(db, tenant(A), async () => {
    await plan();
    assert.deepEqual((await db.query('SELECT role FROM public.goal_levers_cache ORDER BY role')).rows.map((r) => r.role), ['staff'], 'staff gets its own (each block is rolled back)');
    await expectSqlError(db, "INSERT INTO public.goal_levers_cache (seller_id, role, as_of, levers) VALUES ($1, 'owner', '2026-10-01', '{}')", [A], '42501');
    await expectSqlError(db, "UPDATE public.goal_levers_cache SET levers = '{}'", [], '42501');
  });
});

test('another store sees none of it', async () => {
  await asClaims(db, ownerOf(A), () => plan());
  await asClaims(db, ownerOf(B), async () => {
    assert.equal((await db.query('SELECT count(*)::int n FROM public.goal_levers_cache WHERE seller_id = $1', [A])).rows[0].n, 0);
  });
});
