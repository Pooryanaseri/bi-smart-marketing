// Migration 0135: «پیش‌فروش» — reservations before buying stock, real counts, the owner's cap, and a notice to the
// category's buyers that always waits for the owner. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const claims = (c) => db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(c)]);
const pub = async (sql, params) => { await claims({}); try { return await asRole(db, 'app_public_actions', () => q1(sql, params)); } finally { await claims(ownerOf(A)); } };
const reserve = (code, phone, qty, ip = null) => pub('SELECT public.reserve_preorder($1, $2, $3, $4, false, $5) AS s', [code, phone, 'تست', qty, ip]).then((r) => r.s);

test('reservations count for real, the cap is kept, one per number, the page shows only true numbers', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const cat = (await q1('SELECT id FROM public.product_categories LIMIT 1')).id;
    const p = (await q1("SELECT public.create_preorder('کاپشن زمستانی', 'مدل تازه', 2500000, current_date + 20, 3, $1, 'pre:test:1') AS r", [cat])).r;
    assert.equal((await q1("SELECT public.create_preorder('کاپشن زمستانی', NULL, 2500000, current_date + 20, 3, $1, 'pre:test:1') AS r", [cat])).r.id, p.id, 'idempotent');
    assert.equal(await reserve(p.code, '09351230001', 2), 'reserved');
    assert.equal(await reserve(p.code, '09351230001', 1), 'updated');
    assert.equal(await reserve(p.code, '09351230002', 3), 'full', 'the owner\'s real quantity');
    assert.equal(await reserve(p.code, '09351230002', 2), 'reserved');
    const page = (await pub('SELECT public.preorder_page($1) AS p', [p.code])).p;
    assert.deepEqual([page.reserved, page.people, page.cap, page.open], [3, 2, 3, false]);
    assert.equal(await reserve(p.code, '09351230003', 1), 'full');
    assert.equal(await reserve(p.code, 'abc', 1), 'invalid');
    const rep = (await q1('SELECT public.preorder_report() AS r')).r.find((x) => x.id === p.id);
    assert.equal(rep.list.length, 2);

    // the notice: a campaign to the category's buyers that waits for the owner, once
    const n = (await q1('SELECT public.preorder_notify($1, $2) AS r', [p.id, `https://example.ir/p/${p.code}`])).r;
    if (n.customers > 0) {
      const c = await q1('SELECT status, risk -> \'approval_triggers\' AS t, message FROM public.campaigns WHERE id = $1', [n.campaign_id]);
      assert.equal(c.status, 'pending_approval');
      assert.ok(JSON.stringify(c.t).includes('owner_review'));
      assert.doesNotMatch(c.message, /فقط|مهلت|تمام/);
      assert.equal((await q1('SELECT public.preorder_notify($1, $2) AS r', [p.id, `https://example.ir/p/${p.code}`])).r.duplicate, true);
    }
    await expectSqlError(db, 'SELECT public.preorder_notify($1, $2)', [p.id, 'javascript:alert(1)'], '22023');
    await q1('SELECT public.set_preorder_active($1, false)', [p.id]);
    assert.equal(await reserve(p.code, '09351230009', 1), 'closed');
  });
  await asClaims(db, tenant(A), () => expectSqlError(db, "SELECT public.create_preorder('x y', NULL, 1, current_date + 1, NULL, NULL, 'pre:staff:1')", [], '42501'));
});

test('10 new reservations an hour per address', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const p = (await q1("SELECT public.create_preorder('شال', NULL, 100000, current_date + 5, NULL, NULL, 'pre:test:2') AS r")).r;
    const ip = createHash('sha256').update('ip').digest('hex');
    for (let i = 0; i < 10; i++) assert.equal(await reserve(p.code, `0935440${String(i).padStart(4, '0')}`, 1, ip), 'reserved');
    assert.equal(await reserve(p.code, '09354409999', 1, ip), 'rate');
  });
});
