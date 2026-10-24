// Migration 0111: what waiting for credit sales and received cheques costs per customer at the monthly price rise.
// Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const key = () => `t-${randomUUID()}`;
// the books' dates are Tehran dates: just after midnight there, the UTC date is still yesterday
const tehran = (ms) => new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Tehran' }).format(new Date(ms));
const daysAgo = (n) => tehran(Date.now() - n * 864e5);
const TODAY = daysAgo(0);

/** a customer with no books yet; two sales on account (60 and 10 days ago), part of the older one paid */
async function setup() {
  await db.query('SELECT public.acc_init()');
  const cash = (await q1("SELECT id FROM public.acc_accounts WHERE kind = 'cash' AND is_system LIMIT 1")).id;
  const pr = await q1('SELECT id FROM public.products WHERE is_active ORDER BY sku LIMIT 1');
  const c = (await q1(`SELECT id FROM public.customers c WHERE erased_at IS NULL
    AND NOT EXISTS (SELECT 1 FROM public.acc_lines l WHERE l.customer_id = c.id) ORDER BY code LIMIT 1`)).id;
  const sale = (date, price, paid) => db.query('SELECT public.acc_sale($1)', [{ idempotency_key: key(), customer_id: c, date,
    items: [{ product_id: pr.id, quantity: 1, unit_price: price }], payments: paid ? [{ account_id: cash, amount: paid }] : [] }]);
  await sale(daysAgo(60), 1000000, 0);
  await sale(daysAgo(10), 500000, 0);
  // a payment later covers the oldest debt first: 400,000 of the 60-day-old sale stays open
  await db.query('SELECT public.acc_money($1)', [{ kind: 'receipt', idempotency_key: key(), amount: 600000, account_id: cash, customer_id: c }]);
  return c;
}
const row = async (c, rate) => q1('SELECT * FROM public.credit_cost($1::date, $2) WHERE customer_id = $3', [TODAY, rate, c]);

test('receivable: oldest unpaid first, its age and the value lost at the owner\'s monthly rate', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = await setup();
    const r = await row(c, 0.03);
    assert.equal(Number(r.receivable), 900000);
    // 400,000 for 60 days and 500,000 for 10 days
    assert.equal(Number(r.receivable_age_days), Math.round((400000 * 60 + 500000 * 10) / 900000));
    const lost = 400000 * (1 - 1.03 ** (-60 / 30.4375)) + 500000 * (1 - 1.03 ** (-10 / 30.4375));
    assert.equal(Number(r.receivable_value_lost), Math.round(lost));
    assert.equal(r.rate_source, 'owner');
    assert.equal(Number(r.evidence.surcharge_to_break_even['30']), Number((1.03 ** (30 / 30.4375) - 1).toFixed(4)));
    assert.equal(Number((await row(c, 0)).total_cost), 0, 'no price rise, no cost');
  });
});

test('a received cheque: the wait to its due date costs; a bounced one marks the customer', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = await setup();
    const due = tehran(Date.now() + 90 * 864e5);
    const ch = (await q1('SELECT public.acc_cheque($1) AS id', [{ direction: 'received', idempotency_key: key(), cheque_number: '7001',
      amount: 900000, due_date: due, customer_id: c }])).id;
    let r = await row(c, 0.03);
    assert.equal(Number(r.receivable), 0, 'the cheque settled the account');
    assert.deepEqual([r.open_cheques, Number(r.open_cheques_amount), Number(r.cheque_wait_days)], [1, 900000, 90]);
    assert.equal(Number(r.cheque_value_lost), Math.round(900000 * (1 - 1.03 ** (-90 / 30.4375))));
    await db.query("SELECT public.acc_settle_cheque($1, 'bounce')", [ch]);
    r = await row(c, 0.03);
    assert.equal(r.bounced_cheques, 1);
    assert.equal(Number(r.receivable), 900000, 'the debt is back on account');
    assert.ok(['bounced', 'credit_costs_more'].includes(r.verdict));
  });
});

test('owner only; a rate out of range is refused; another store sees none of it', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = await setup();
    await expectSqlError(db, 'SELECT * FROM public.credit_cost($1::date, 0.5)', [TODAY], '22023');
    const r = await row(c, null);
    assert.ok(['owner', 'price_index', 'none'].includes(r.rate_source));
    if (r.rate_source === 'none') assert.equal(Number(r.total_cost), 0, 'without a rate the wait is not priced');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);
    await expectSqlError(db, 'SELECT * FROM public.credit_cost($1::date)', [TODAY], '42501');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(B))]);
    assert.equal((await q1('SELECT count(*)::int n FROM public.credit_cost($1::date, 0.03) WHERE customer_id = $2', [TODAY, c])).n, 0);
  });
  assert.equal((await q1("SELECT has_function_privilege('anon', 'public.credit_cost(date,numeric)', 'EXECUTE') AS x")).x, false);
});
