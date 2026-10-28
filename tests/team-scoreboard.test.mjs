// Migration 0146: «تیم فروش» — each member's share of the profit, from who recorded each valid invoice.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const STAFF = tenant(A).sub, OWNER = ownerOf(A).sub;
const RANGE = ['2030-01-01', '2030-01-31'];   // a month with only this test's sales
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const admin = (fn) => asRole(db, 'none', fn, 'authenticated');
const board = async () => (await db.query('SELECT * FROM public.team_scoreboard($1, $2)', RANGE)).rows;

async function sale(by, n, { profit = 100000, discount = 0, status = 'completed', customer = null } = {}) {
  return admin(async () => (await db.query(`INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, discount_amount, total_amount, net_profit, purchased_at, recorded_by)
    VALUES ($1, $2, $3, $4, 500000, $5::numeric, 500000 - $5::numeric, $6, '2030-01-10 12:00', $7) RETURNING id`, [A, customer, `TS-${n}`, status, discount, profit, by])).rows[0].id);
}

test('per member: profit, share, invoices, known customers, manual discounts; system sales apart; cancelled never count', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const cust = (await db.query('SELECT id FROM public.customers ORDER BY code LIMIT 1')).rows[0].id;
    await sale(STAFF, 1, { profit: 300000, customer: cust });
    await sale(STAFF, 2, { profit: 100000, discount: 50000 });
    await sale(OWNER, 3, { profit: 200000 });
    await sale(null, 4, { profit: 400000 });
    await sale(STAFF, 5, { profit: 999999, status: 'cancelled' });
    const rows = await board();
    const staff = rows.find((r) => r.user_id === STAFF), owner = rows.find((r) => r.user_id === OWNER), sys = rows.find((r) => r.user_id === null);
    assert.equal(staff.invoices, 2);
    assert.equal(Number(staff.net_profit), 400000);
    assert.equal(Number(staff.profit_share), 0.4);
    assert.equal(Number(staff.identified_share), 0.5);
    assert.equal(Number(staff.manual_discount), 50000);
    assert.equal(Number(owner.net_profit), 200000);
    assert.equal(Number(sys.net_profit), 400000, 'sales no member recorded');
    assert.equal(rows.at(-1).user_id, null, 'system last');
    assert.equal(rows.reduce((s, r) => s + Number(r.profit_share), 0), 1);
  });
});

test('a member sees only their own row; names are the owner\'s to set', async () => {
  await asClaims(db, tenant(A), async () => {
    await sale(STAFF, 6);
    await sale(OWNER, 7);
    const rows = await board();
    assert.deepEqual(rows.map((r) => r.user_id), [STAFF]);
    await expectSqlError(db, 'SELECT public.set_member_display_name($1, $2)', [STAFF, 'علی'], '42501');
  });
  await asClaims(db, ownerOf(A), async () => {
    await sale(STAFF, 8);
    await db.query('SELECT public.set_member_display_name($1, $2)', [STAFF, '  علی  ']);
    assert.equal((await board()).find((r) => r.user_id === STAFF).display_name, 'علی');
    await expectSqlError(db, 'SELECT public.set_member_display_name($1, $2)', [seedUuid('nobody'), 'x'], 'P0002');
    await expectSqlError(db, "UPDATE public.seller_members SET display_name = 'x'", [], '42501');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(B))]);
    assert.equal((await board()).length, 0, 'another store sees nothing of it');
  });
});
