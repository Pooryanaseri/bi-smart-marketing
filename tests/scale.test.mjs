// Migration 0072: what only a large store showed. Rolled-back transactions.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const JOB = { sub: '00000000-0000-0000-0000-00000000a0b5', role: 'authenticated', seller_id: A };
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];

test('Fisher test with the counts of a large store: a probability, not an underflow error; small counts unchanged', async () => {
  const big = Number((await q1('SELECT app.fisher_greater(3000, 25000, 25000, 300000) AS p')).p);
  assert.ok(Number.isFinite(big) && big >= 0 && big <= 1, String(big));
  assert.ok(big < 1e-50, 'far more co-purchases than chance: a tiny p-value');
  const none = Number((await q1('SELECT app.fisher_greater(2083, 25000, 25000, 300000) AS p')).p);
  assert.ok(none > 0.4 && none <= 1, `about the expected count: no evidence (${none})`);
  // a hand-checked small case: 2x2 table [[3,1],[1,3]] (one-sided p = 17/70)
  assert.ok(Math.abs(Number((await q1('SELECT app.fisher_greater(3, 4, 4, 8) AS p')).p) - 17 / 70) < 1e-9);
});

test('ml_score: at most 3 contributions per customer, largest first', async () => {
  await asClaims(db, JOB, async () => {
    await asRole(db, 'app_worker', () => db.query("SELECT public.ml_score('churn_logreg', '2026-09-27')"));
    const rows = await asRole(db, 'none', async () => (await db.query(`SELECT explanation -> 'top_contributions' AS t FROM public.ml_predictions
      WHERE seller_id = $1 AND model_key = 'churn_logreg' AND as_of = '2026-09-27' AND source = 'model'`, [A])).rows);
    assert.ok(rows.length > 0, 'the seeded store has a champion churn model');
    for (const { t } of rows) {
      assert.ok(t.length >= 1 && t.length <= 3, JSON.stringify(t));
      for (let i = 1; i < t.length; i++) assert.ok(Math.abs(t[i - 1].contribution) >= Math.abs(t[i].contribution), JSON.stringify(t));
    }
  });
});

test('0073 membership memo: per transaction and identity; a revoked membership counts at once, even in the same transaction', async () => {
  const { ownerOf, tenant } = await import('./helpers.mjs');
  const B = seedUuid('seller:arian');
  const staff = tenant(A);
  await asClaims(db, staff, async () => {
    const seen = async () => Number((await q1('SELECT count(*) AS n FROM public.customers')).n);
    const n = await seen();
    assert.ok(n > 0, 'a staff member sees their store');
    assert.equal(await seen(), n, 'the memo answers the same');
    // another identity in the same transaction: its own lookup (the other store's owner sees the other store only)
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(B))]);
    assert.equal(Number((await q1('SELECT count(*) AS n FROM public.customers WHERE seller_id = $1', [A])).n), 0);
    assert.ok(Number((await q1('SELECT count(*) AS n FROM public.customers')).n) > 0);
    // back to the staff member, whose membership is revoked now: nothing, at once
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(staff)]);
    assert.equal(await seen(), n);
    await asRole(db, 'none', () => db.query("UPDATE public.seller_members SET status = 'revoked' WHERE seller_id = $1 AND user_id = $2", [A, staff.sub]));
    assert.equal(await seen(), 0, 'revoked: the memo is cleared by the change');
  });
});

test('0073 import: the possible-duplicate warning still names the other customer with the same mobile', async () => {
  const { ownerOf } = await import('./helpers.mjs');
  await asClaims(db, ownerOf(A), async () => {
    const r = (await q1("SELECT public.import_batch('customers', $1, $2::jsonb) AS r", [`dup-${Date.now()}-x`,
      JSON.stringify([{ code: 'DUP-1', phone: '۰۹۱۲۷۷۷۸۸۸۹' }, { code: 'DUP-2', phone: '+989127778889' }])])).r;
    const w = (await db.query("SELECT record_key, value_preview FROM public.import_errors WHERE batch_id = $1 AND code = 'possible_duplicate_customer' ORDER BY row_number",
      [r.batch_id])).rows;
    assert.deepEqual(w, [{ record_key: 'DUP-1', value_preview: 'DUP-2' }, { record_key: 'DUP-2', value_preview: 'DUP-1' }]);
  });
});

test('0073 seller memo: the same claims under another database role get their own answer', async () => {
  // a job identity (no membership): trusted as app_worker, nobody as a plain authenticated session
  await asClaims(db, JOB, async () => {
    assert.equal((await q1('SELECT app.current_seller_id() AS s')).s, null, 'authenticated without membership: no seller');
    assert.equal((await asRole(db, 'app_worker', () => q1('SELECT app.current_seller_id() AS s'))).s, A, 'the worker role is trusted');
    assert.equal((await q1('SELECT app.current_seller_id() AS s')).s, null, 'back to authenticated: no seller again');
  });
});
