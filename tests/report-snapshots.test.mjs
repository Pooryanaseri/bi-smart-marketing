// Migration 0092: returns, repeat-purchase and discount-response reports stored nightly and read back while still true.
// Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-00000000a0d2', role: 'authenticated', seller_id: seller });
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const rows = async (sql, params) => (await db.query(sql, params)).rows;

/** the night's step as the worker, then back to the owner; the snapshots made to look an hour old (the 15-minute margin) */
async function storeReports(seller = A) {
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB(seller))]);
  const r = await asRole(db, 'app_worker', async () => (await q1('SELECT public.store_report_snapshots($1::date) AS r', [SEED_ANCHOR])).r);
  await asRole(db, 'none', () => db.query("UPDATE public.report_snapshots SET computed_at = now() + interval '1 hour' WHERE seller_id = $1", [seller]));
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(seller))]);
  return r;
}
const REPORTS = [
  ['SELECT * FROM public.return_rates($1::date, 90)', 'SELECT * FROM public.return_rates_fast($1::date, 90)'],
  ['SELECT * FROM public.return_rates($1::date, 180)', 'SELECT * FROM public.return_rates_fast($1::date, 180)'],
  ['SELECT * FROM public.return_rates($1::date, 365)', 'SELECT * FROM public.return_rates_fast($1::date, 365)'],
  ['SELECT * FROM public.replenishment_report($1::date)', 'SELECT * FROM public.replenishment_report_fast($1::date)'],
  ['SELECT * FROM public.product_discount_response($1::date)', 'SELECT * FROM public.product_discount_response_fast($1::date)'],
];

test('stored reports read back exactly as computed live: same rows, same order, same values', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const r = await storeReports();
    assert.equal(r.stored, 5);
    for (const [live, fast] of REPORTS) {
      const want = await rows(live, [SEED_ANCHOR]);
      assert.ok(want.length > 0, live);
      assert.deepEqual(await rows(fast, [SEED_ANCHOR]), want, fast);
    }
  });
});

test('the snapshot is what the page reads, until the data changes; then live again', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await storeReports();
    // mark the stored rows: the fast read shows the mark, so it really reads the snapshot
    await asRole(db, 'none', () => db.query(`UPDATE public.report_snapshots
      SET rows = jsonb_set(rows, '{0,verdict}', '"marked"') WHERE seller_id = $1 AND report = 'replenishment'`, [A]));
    assert.equal((await q1('SELECT verdict FROM public.replenishment_report_fast($1::date) LIMIT 1', [SEED_ANCHOR])).verdict, 'marked');
    // a product's cycle set by the owner: the report computes live at once
    // (the snapshot was moved an hour ahead, so the change is moved past it; the trigger would stamp it now)
    await asRole(db, 'none', async () => {
      await db.query('ALTER TABLE public.products DISABLE TRIGGER products_touch_updated_at');
      await db.query("UPDATE public.products SET updated_at = now() + interval '2 hours' WHERE seller_id = $1 AND id = (SELECT id FROM public.products WHERE seller_id = $1 LIMIT 1)", [A]);
    });
    assert.notEqual((await q1('SELECT verdict FROM public.replenishment_report_fast($1::date) LIMIT 1', [SEED_ANCHOR])).verdict, 'marked');
  });
  await asClaims(db, ownerOf(A), async () => {
    await storeReports();
    await asRole(db, 'none', () => db.query(`UPDATE public.report_snapshots
      SET rows = (SELECT jsonb_agg(e || '{"verdict": "marked"}') FROM jsonb_array_elements(rows) e)
      WHERE seller_id = $1 AND report = 'return_rates' AND params = '365'`, [A]));
    const fast = () => q1("SELECT verdict FROM public.return_rates_fast($1::date, 365) WHERE dimension = 'overall'", [SEED_ANCHOR]);
    assert.equal((await fast()).verdict, 'marked');
    // a return reason removed: same time stamps, one fewer: live again
    const rr = await asRole(db, 'none', async () => (await q1('SELECT invoice_id FROM public.return_reasons WHERE seller_id = $1 LIMIT 1', [A])));
    assert.ok(rr, 'the seed has return reasons');
    await asRole(db, 'none', () => db.query('DELETE FROM public.return_reasons WHERE seller_id = $1 AND invoice_id = $2', [A, rr.invoice_id]));
    assert.equal((await fast()).verdict, 'store');
  });
});

test('no names are stored: customer rows keep only the id; the name is read now, and an erasure shows at once', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await storeReports();
    const stored = await asRole(db, 'none', async () => (await q1(`SELECT rows FROM public.report_snapshots
      WHERE seller_id = $1 AND report = 'return_rates' AND params = '365'`, [A])).rows);
    const customers = stored.filter((r) => r.dimension === 'customer');
    assert.ok(customers.every((r) => r.label === null));
    const json = JSON.stringify(stored);
    const names = await asRole(db, 'none', async () => (await rows("SELECT first_name, last_name, phone FROM public.customers WHERE seller_id = $1 AND first_name IS NOT NULL", [A])));
    for (const n of names) {
      if (n.phone) assert.ok(!json.includes(n.phone), 'phone stored');
      assert.ok(!json.includes(`${n.first_name} ${n.last_name}`), 'name stored');
    }
    if (customers.length) {
      const live = await rows("SELECT key, label FROM public.return_rates($1::date, 365) WHERE dimension = 'customer'", [SEED_ANCHOR]);
      assert.deepEqual(await rows("SELECT key, label FROM public.return_rates_fast($1::date, 365) WHERE dimension = 'customer'", [SEED_ANCHOR]), live);
    }
  });
});

test('only the worker stores reports; a store sees only its own', async () => {
  for (const role of ['authenticated', 'anon']) {
    assert.equal((await q1("SELECT has_function_privilege($1, 'public.store_report_snapshots(date)', 'EXECUTE') AS x", [role])).x, false, role);
  }
  await asClaims(db, ownerOf(A), async () => {
    await storeReports();
    await expectSqlError(db, "UPDATE public.report_snapshots SET rows = '[]'", [], '42501');
  });
  await asClaims(db, tenant(A), async () => {
    await storeReports();
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);
    assert.equal((await q1('SELECT count(*)::int n FROM public.report_snapshots')).n, 5, 'staff reads the same reports');
  });
  await asClaims(db, ownerOf(A), async () => {
    await storeReports();
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(B))]);
    assert.equal((await q1('SELECT count(*)::int n FROM public.report_snapshots WHERE seller_id = $1', [A])).n, 0);
  });
});
