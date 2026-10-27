// Migration 0131: «۵ تماس امروز» — late regulars who agreed to marketing, with evidence; one tap records the call,
// and the customer leaves the list for 14 days. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const AS_OF = '2026-10-01';
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const list = async () => (await db.query('SELECT * FROM public.call_list($1::date, 5)', [AS_OF])).rows;

test('five late regulars, ranked, each with its evidence, only with marketing consent', async () => {
  await asClaims(db, tenant(A), async () => {
    const rows = await list();
    assert.ok(rows.length > 0 && rows.length <= 5);
    for (const r of rows) {
      assert.ok(r.orders >= 2 && r.days_since > 1.5 * r.usual_days, `${r.name}: late regular`);
      assert.ok(r.phone && Number(r.year_spend) > 0);
    }
    assert.ok(Number(rows[0].score) >= Number(rows.at(-1).score), 'ranked');
    const ids = rows.map((r) => r.customer_id);
    const c = await asRole(db, 'none', async () => (await db.query(
      'SELECT bool_and(marketing_consent AND NOT archived_for_marketing) AS ok FROM public.customers WHERE id = ANY($1)', [ids])).rows[0].ok);
    assert.equal(c, true);
  });
});

test('a recorded call takes the customer off the list; a second tap the same day adds nothing; staff may record', async () => {
  await asClaims(db, tenant(A), async () => {
    const [first] = await list();
    const key = `call:${first.customer_id}:${AS_OF}`;
    await db.query("SELECT public.record_call($1, 'will_buy', NULL, $2)", [first.customer_id, key]);
    await db.query("SELECT public.record_call($1, 'no_answer', NULL, $2)", [first.customer_id, key]);
    assert.equal((await db.query('SELECT count(*)::int n FROM public.call_logs WHERE customer_id = $1', [first.customer_id])).rows[0].n, 1);
    assert.ok(!(await list()).some((r) => r.customer_id === first.customer_id), 'off the list for 14 days');
    const r = (await db.query('SELECT public.call_results(30) AS r')).rows[0].r;
    assert.equal(r.calls, 1);
    assert.equal(r.reached, 1);
    await expectSqlError(db, "SELECT public.record_call($1, 'bribe', NULL, 'call:x:yyyyyyyy')", [first.customer_id], '22023');
  });
});

test('another store\'s customer cannot be recorded', async () => {
  const b = (await db.query("SELECT id FROM public.customers WHERE seller_id = $1 LIMIT 1", [seedUuid('seller:arian')])).rows[0];
  await asClaims(db, ownerOf(A), () => expectSqlError(db, "SELECT public.record_call($1, 'reached', NULL, 'call:cross:tenant')", [b.id], 'P0002'));
});
