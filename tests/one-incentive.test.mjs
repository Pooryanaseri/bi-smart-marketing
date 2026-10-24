// Migration 0106: one reward currency. Redeemable loyalty points become purchase credit each night; the ledger and the
// wallet stay in balance; a rerun the same day converts nothing. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const JOB = { sub: '00000000-0000-0000-0000-00000000a0b9', role: 'authenticated', seller_id: A };
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const claims = (c) => db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(c)]);
const asWorker = async (sql, params) => { await claims(JOB); const r = await asRole(db, 'app_worker', () => q1(sql, params)); await claims(ownerOf(A)); return r; };

test('redeemable points become purchase credit at the store\'s point value; once a day; ledgers balance', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await asWorker('SELECT public.accrue_loyalty($1::date) AS r', [SEED_ANCHOR]);
    await asRole(db, 'none', () => db.query('UPDATE public.loyalty_programs SET min_redeem_points = 1000000 WHERE seller_id = $1', [A]));
    assert.equal((await asWorker('SELECT public.convert_loyalty_points($1::date) AS c', ['2026-09-30'])).c.converted, 0, 'below the minimum: points wait');
    // CI's nightly run may already have converted: a minimum of 1 point makes what is left due again
    await asRole(db, 'none', () => db.query('UPDATE public.loyalty_programs SET min_redeem_points = 1 WHERE seller_id = $1', [A]));
    const pg = await q1('SELECT min_redeem_points, point_value_toman::float8 AS v FROM public.loyalty_programs');
    const due = (await db.query('SELECT customer_id, points_balance FROM public.loyalty_accounts WHERE points_balance >= $1', [pg.min_redeem_points])).rows;
    assert.ok(due.length > 0, 'the seed has customers above the minimum');
    const wallet = async (c) => Number((await q1('SELECT balance FROM public.wallet_accounts WHERE customer_id = $1', [c]))?.balance ?? 0);
    const before = await wallet(due[0].customer_id);
    const r = (await asWorker('SELECT public.convert_loyalty_points($1::date) AS c', [SEED_ANCHOR])).c;
    assert.equal(r.converted, due.length);
    assert.equal(r.credit, due.reduce((t, d) => t + d.points_balance, 0) * pg.v);
    assert.equal(await wallet(due[0].customer_id), before + due[0].points_balance * pg.v);
    assert.equal((await q1('SELECT points_balance FROM public.loyalty_accounts WHERE customer_id = $1', [due[0].customer_id])).points_balance, 0);
    assert.equal((await asWorker('SELECT public.convert_loyalty_points($1::date) AS c', [SEED_ANCHOR])).c.converted, 0, 'nothing left the same day');
    assert.deepEqual((await db.query('SELECT * FROM public.wallet_audit()')).rows, []);
    assert.deepEqual((await db.query('SELECT * FROM public.loyalty_audit()')).rows, []);
  });
});

test('only the worker converts; customer messages speak of purchase credit', async () => {
  for (const role of ['authenticated', 'anon']) {
    assert.equal((await q1("SELECT has_function_privilege($1, 'public.convert_loyalty_points(date)', 'EXECUTE') AS x", [role])).x, false, role);
  }
  await asClaims(db, ownerOf(A), async () => {
    await expectSqlError(db, 'SELECT public.convert_loyalty_points($1::date)', [SEED_ANCHOR], '42501');
    const m = (await q1("SELECT app.wallet_credit_message('فروشگاه', 50000, 14) AS m")).m;
    assert.match(m, /اعتبار خرید/);
    assert.doesNotMatch(m, /کیف پول/);
    assert.doesNotMatch((await q1("SELECT app.suggestion_message('referral_invite', 0, 'فروشگاه') AS m")).m, /کیف پول/);
  });
});
